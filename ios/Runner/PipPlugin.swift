import AVKit
import Accelerate
import CoreImage
import Darwin
import Flutter
import UIKit

/// Picture-in-Picture for the video texture rendered by media_kit (mpv).
///
/// mpv renders into `CVPixelBuffer`s owned by a `FlutterTexture` that is
/// private to media_kit_video, so the engine's texture registry is hooked to
/// map texture ids to textures and to get notified of new frames. Frames of the
/// tracked texture are copied and fed to an `AVSampleBufferDisplayLayer`, which
/// is used as the PiP content source (iOS 15+).
final class PipPlugin: NSObject, FlutterPlugin {
  private static let channelName = "com.example.piliplus/pip"

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = PipPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
    TextureTracker.install(on: registrar.textures())
    // 注册即落一行 session start：只要文件存在，就说明原生插件真的被注册过。
    // 反过来，如果用户报「PiP 卡」但连这行都没有，问题根本不在帧链路，
    // 而是 App 没进到原生插件（或装错了版本）。
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
    let build = info?["CFBundleVersion"] as? String ?? "unknown"
    PipTrace.log(
      "session start: version=\(version)(\(build)) system=\(UIDevice.current.systemVersion) "
        + "model=\(deviceModelIdentifier())"
    )
    // 142: 常驻主线程延迟探针，把前台 position gap 对上「原生主线程到底被堵多久」。
    MainThreadStallProbe.shared.start()
  }

  /// `UIDevice.model` 只说 "iPhone"，这里取真正的硬件标识（如 iPhone12,1）。
  private static func deviceModelIdentifier() -> String {
    var info = utsname()
    _ = uname(&info)
    return withUnsafeBytes(of: &info.machine) { raw in
      String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    }
  }

  private let channel: FlutterMethodChannel
  private var _session: AnyObject?

  @available(iOS 15.0, *)
  private var session: PipSession? {
    get { _session as? PipSession }
    set { _session = newValue }
  }

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    TextureTracker.onFrameAvailable = { [weak self] textureId in
      guard #available(iOS 15.0, *), let session = self?.session,
        session.textureId == textureId
      else { return }
      session.frameAvailable()
    }
    TextureTracker.onTextureUnregistered = { [weak self] textureId in
      // The engine calls this on the platform thread, but keep the hop so
      // session state is only touched on main.
      DispatchQueue.main.async {
        guard #available(iOS 15.0, *), let session = self?.session else { return }
        session.textureUnregistered(textureId)
      }
    }
    TextureTracker.onTextureRegistered = { [weak self] textureId in
      // 播放器重建会注册一个新 texture；PiP 窗口还在（或正 hold 最后一帧）时
      // 自动把源切到新纹理，否则会一直冻在旧 id 的最后一帧。
      DispatchQueue.main.async {
        guard #available(iOS 15.0, *), let session = self?.session else { return }
        session.textureRegistered(textureId)
      }
    }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard #available(iOS 15.0, *) else {
      result(call.method == "isAvailable" ? false : nil)
      return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    // 165: 这是 FlutterMethodChannel 回调、跑在主线程。原来每来一次通道调用就
    // args.keys.sorted() + 插值拼串再写日志，全是主线程 String 开销（通道调用很频繁，
    // 含 PiP 状态/位置更新）。这里只记方法名，不再排序/遍历参数，削掉主线程排序+拼串。
    PipTrace.log("handle(\(call.method))")
    switch call.method {
    case "isAvailable":
      result(AVPictureInPictureController.isPictureInPictureSupported())
    case "enter":
      guard let textureId = (args["textureId"] as? NSNumber)?.int64Value else {
        result(FlutterError(code: "ARGS", message: "textureId is required", details: nil))
        return
      }
      let session: PipSession
      if let current = self.session {
        if current.textureId != textureId {
          // A player rebuild changes the Flutter texture id while PiP is on
          // screen. Tearing the controller down here drops the PiP window and
          // leaves only the audio track alive. Keep the controller/layer and
          // retarget the frame source; the last frame stays visible until the
          // new texture produces its first frame.
          current.retarget(to: textureId, reason: "enter")
        } else {
          current.releaseSurfaceHold(reason: "enter-same-texture")
        }
        session = current
      } else {
        session = PipSession(textureId: textureId) { [weak self] method, arguments in
          self?.channel.invokeMethod(method, arguments: arguments)
        }
        session.onStop = { [weak self, weak session] in
          // Keep the session alive while armed for auto-enter.
          guard let self, let session, self.session === session,
            session.shouldTeardownOnStop
          else { return }
          self.tearDown()
        }
        self.session = session
      }
      session.configure(
        width: (args["width"] as? NSNumber)?.doubleValue ?? 16,
        height: (args["height"] as? NSNumber)?.doubleValue ?? 9
      )
      session.update(args)
      if args["autoEnter"] as? Bool == true {
        session.autoEnter = true
      } else {
        session.start()
      }
      result(nil)
    case "update":
      session?.update(args)
      result(nil)
    case "requestStart":
      // 由 Dart 在按 Home 退后台时显式请求。sample buffer contentSource
      // 不会因为 canStartPictureInPictureAutomaticallyFromInline 自动起小窗。
      session?.requestStart()
      result(nil)
    case "disableAutoEnter":
      if let session {
        session.noteAutoEnterDisabled()
        session.autoEnter = false
        if !session.isActive && !session.shouldKeepOnDisarm {
          tearDown()
        }
      }
      result(nil)
    case "dispose":
      if let session, session.deferTeardownForDispose() {
        PipTrace.log("dispose: deferred while PiP surface is active")
      } else {
        tearDown()
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @available(iOS 15.0, *)
  private func tearDown() {
    session?.invalidate()
    session = nil
  }
}

// MARK: - Session


// MARK: - PiP trace
//
// 6S 画中画卡帧查了多轮都没定位到具体断点，因为关键状态全在内存里、取不出来。
// 这里把每一步的实际值写到 Documents/pip_trace.log：用户进一次播放页、点一次
// 画中画、回一次主屏，就能拿到完整链路，不用再猜。
// 只写不读，任何异常都吞掉，绝不影响播放。
enum PipTrace {
  private static let queue = DispatchQueue(label: "com.example.piliplus.piptrace")
  /// 单文件上限 8MB；超过后只保留末尾一半，避免逐帧日志无限增长。
  private static let maxBytes = 8 * 1024 * 1024
  private static let keepBytes = maxBytes / 2
  /// 逐帧的 pts/enqueue/frame 三连日志每 60 帧采样一次；异常日志不降频。
  private static let frameSampleEvery = 60
  private static var fileURL: URL? = {
    guard
      let dir = FileManager.default.urls(
        for: .documentDirectory, in: .userDomainMask
      ).first
    else { return nil }
    return dir.appendingPathComponent("pip_trace.log")
  }()

  /// 以下状态只在 `queue` 上读写：常驻句柄避免每行 open/close。
  private static var handle: FileHandle?
  /// 当前文件字节数；-1 表示尚未探测。
  private static var fileBytes = -1

  /// 逐帧日志采样计数。`process` 在 frameQueue 上调用，单独加锁。
  private static let sampleLock = NSLock()
  private static var frameCount = 0

  /// 170: 当前「重活阶段」标记（线程安全）。主线程堵（main-stall）时把这个阶段一起
  /// 记下来，就能看出堵的那一刻别的线程在做什么（播放解析/评论解析/PiP拷帧…），
  /// 从而点出是谁持锁让主线程在 __psynch_cvwait 上等。
  private static let phaseLock = NSLock()
  private static var _phase = "idle"
  static func setPhase(_ p: String) {
    phaseLock.lock(); _phase = p; phaseLock.unlock()
  }
  static func phase() -> String {
    phaseLock.lock(); defer { phaseLock.unlock() }; return _phase
  }

  /// 每帧调用一次，决定这一帧是否写逐帧日志（首帧与每 60 帧一次）。
  static func shouldLogFrame() -> Bool {
    sampleLock.lock()
    defer { sampleLock.unlock() }
    frameCount &+= 1
    return frameCount == 1 || frameCount % frameSampleEvery == 0
  }

  static func log(_ message: String) {
    let line = "[\(Date().timeIntervalSince1970)] \(message)\n"
    queue.async {
      guard let url = fileURL, let data = line.data(using: .utf8) else { return }
      writeLocked(data, url: url)
    }
  }

  /// 只在 `queue` 上调用：追加一行，必要时滚动截断。
  private static func writeLocked(_ data: Data, url: URL) {
    // 句柄打不开时直接丢这一行：绝不能退回 `data.write(to:)`，那会把
    // 已有日志整文件覆盖掉。日志允许丢行，但不允许毁证据。
    guard let fileHandle = openHandle(url) else { return }
    do {
      // 常驻句柄的写位置停在上次结尾；显式 seek 到末尾保证只追加，
      // 否则句柄位置不对会覆盖已有日志。
      _ = try fileHandle.seekToEnd()
      try fileHandle.write(contentsOf: data)
      fileBytes += data.count
      if fileBytes > maxBytes {
        fileBytes = rotate(url: url, handle: fileHandle)
      }
    } catch {
      // 句柄失效（例如文件被外部删掉）：丢弃缓存，下次重开。
      try? fileHandle.close()
      handle = nil
      fileBytes = -1
    }
  }

  /// 只在 `queue` 上调用。
  private static func openHandle(_ url: URL) -> FileHandle? {
    if let existing = handle { return existing }
    if !FileManager.default.fileExists(atPath: url.path) {
      _ = FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    guard let opened = try? FileHandle(forWritingTo: url) else { return nil }
    if fileBytes < 0 {
      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
      fileBytes = (attributes?[.size] as? Int) ?? 0
    }
    handle = opened
    return opened
  }

  /// 超过上限时截断为末尾约一半，并丢掉第一行残片保证整行完整。
  /// 只在 `queue` 上调用，返回截断后的字节数。
  private static func rotate(url: URL, handle: FileHandle) -> Int {
    try? handle.close()
    PipTrace.handle = nil
    // 只读末尾一半：升级用户可能已有上百 MB 的旧日志，整文件读入会
    // 在后台瞬间申请同等内存。失败返回 -1（未知），下一次写重新 stat。
    guard let reader = try? FileHandle(forReadingFrom: url) else { return -1 }
    defer { try? reader.close() }
    guard let size = try? reader.seekToEnd() else { return -1 }
    let keep = UInt64(keepBytes)
    guard size > keep else { return Int(size) }
    let tailData: Data?
    do {
      try reader.seek(toOffset: size - keep)
      tailData = try reader.read(upToCount: keepBytes)
    } catch {
      return -1
    }
    guard let tailData else { return -1 }
    var tail = tailData[...]
    if let newline = tail.firstIndex(of: 0x0A) {
      let afterNewline = tail.index(after: newline)
      if afterNewline < tail.endIndex {
        tail = tail[afterNewline...]
      }
    }
    let trimmed = Data(tail)
    do {
      try trimmed.write(to: url, options: .atomic)
    } catch {
      return -1
    }
    return trimmed.count
  }
}

@available(iOS 15.0, *)
private final class PipSession: NSObject {
  /// Upper bound of the longest side of the frames sent to PiP.
  private static let maxDimension = 1920.0
  /// 预热节流间隔：只用于「已 arm / 已请求启动，但 PiP 还没真正显示」的阶段。
  /// 一旦进入 PiP 就完全不节流，只保留 latest-wins 的在途帧合并。
  ///
  /// 0.5s 的间隔在 PiP 状态漏判时会把画面压到 ~2fps（实测 stat-fps 0.3-2.6、
  /// throttleDrops 90%+）。这里改为按「不超过 ~30fps」限速：只削掉高帧率突发，
  /// 24/30fps 片源不再被削，省电意图保留。
  private static let idleFrameInterval = 1.0 / 30.0
  /// 30fps 阈值附近的调度抖动容差，避免源本来就是 30fps 时被误丢。
  private static let idleFrameTolerance = 0.002
  /// 一次落盘，方便真机日志核对「改前 500ms / 改后 33ms」。
  private static var throttleConfig: String {
    "idleMs=\(Int(Self.idleFrameInterval * 1000)) "
      + "toleranceMs=\(Int(Self.idleFrameTolerance * 1000)) "
      + "maxFps=\(Int(1.0 / Self.idleFrameInterval))"
  }

  /// How long a held surface may wait for the new texture's first frame before
  /// the presentation is paused. The PiP window is never torn down here.
  private static let holdTimeout: TimeInterval = 8
  /// Retry cadence for a hold that still has no frame after a timeout.
  private static let holdRetryInterval: TimeInterval = 4
  /// 182: lite 模式出帧间隔（~10fps）。
  ///
  /// 依据 build179 diag：单帧 copy 36~117ms + enqueue 129~303ms，
  /// 全速灌帧必然堆积。限到 10fps 后每帧预算 100ms 仍然紧张，
  /// 但队列不再持续满载，enqueue 的阻塞时间会明显回落。
  private static let liteFrameInterval: TimeInterval = 0.09
  /// Bounded retries before the terminal stalled state is logged.
  private static let maxHoldRetries = 4

  /// Retargetable: a player rebuild registers a new Flutter texture while the
  /// PiP window must stay alive on the old one until the new source shows.
  private(set) var textureId: Int64
  var onStop: (() -> Void)?
  private(set) var isActive = false
  /// dispose() arrived while the PiP surface was still visible. The controller
  /// is kept until DidStop, otherwise the window disappears and only audio
  /// keeps playing.
  private(set) var pendingTeardown = false
  /// The surface is being held on the last frame while a new texture is
  /// expected. While this is set the layer/controller must never be torn down.
  private var surfaceHoldStorage = false
  private let surfaceLock = NSLock()
  private var surfaceEpoch = 0
  private var holdAutoPaused = false
  private var holdRetryCount = 0
  /// Main thread: whether the last successfully enqueued frame is still on
  /// screen (diagnostics + hold bookkeeping).
  private var hasRetainedSurfaceFrame = false
  /// Dimensions of the last enqueued frame, for `pip-surface` diagnostics.
  private var retainedSurfaceFrameWidth = 0
  private var retainedSurfaceFrameHeight = 0
  /// New texture seen while the old one is still alive. Adopt it only after
  /// the old source unregisters, so an unrelated registration cannot steal
  /// the PiP surface and blank it.
  private var pendingTextureId: Int64?
  /// Diagnostics: texture switches that happened while PiP was visible.
  private var retargetDuringPipCount = 0
  /// Diagnostics: subset of the above while AVKit reported the PiP window
  /// actually on screen (not just an armed session).
  private var retargetDuringVisiblePipCount = 0

  var autoEnter = false {
    didSet { updateAutoEnter() }
  }

  /// Keep the session alive while armed for auto-enter; a deferred dispose
  /// additionally needs the session to survive until PiP actually stops.
  var shouldTeardownOnStop: Bool { !autoEnter || pendingTeardown }

  /// Do not tear the session down while a PiP window is actually visible.
  /// An in-flight start has no surface to lose; keeping it alive is exactly
  /// the C57 regression (window pops up after returning to the foreground).
  var shouldKeepOnDisarm: Bool {
    controller.isPictureInPictureActive
  }

  private var surfaceHeld: Bool {
    get {
      surfaceLock.lock()
      defer { surfaceLock.unlock() }
      return surfaceHoldStorage
    }
    set {
      surfaceLock.lock()
      surfaceHoldStorage = newValue
      surfaceLock.unlock()
    }
  }

  private let sendEvent: (String, Any?) -> Void
  private let sourceView: SampleBufferView
  private let displayLayer: AVSampleBufferDisplayLayer
  private let timebase: CMTimebase
  private var controller: AVPictureInPictureController!
  private var possibleObservation: NSKeyValueObservation?
  private var observers: [NSObjectProtocol] = []
  private var enteredBackground = false

  private var isPlaying = false
  private var isBuffering = false
  private var isLive = false
  private var speed = 1.0
  /// Latest playback position pushed by Dart, in milliseconds.
  private var positionMs: Int64 = 0
  /// 182: 上次真正写入 timebase 的速率，用于判断是否需要重锚定。
  private var lastTimebaseRate: Double = -1
  private var duration = CMTime.zero
  private var pendingStart = false
  /// `startPictureInPicture()` 已调用、但还没收到 DidStart/DidStop 的过渡期。
  /// 这段时间必须满帧供片，否则起小窗的动画会卡。
  private var pipStartRequested = false
  /// 启动失败后自动补一次期间为真，避免失败回调连环重试。
  private var startRetryScheduled = false
  private var stopRequested = false
  private var restoring = false
  /// Whether to leave the app once PiP has started, see `start()`.
  private var backgroundOnStart = false
  private var frameInFlight = false
  private var lastFrameTime: CFTimeInterval = 0
  private var frameInFlightSince: CFTimeInterval = 0
  /// 182: lite（PiP 小窗）模式下的最小出帧间隔。
  ///
  /// 实测 AVSampleBufferDisplayLayer 在 6S 上处理一帧要 130~300ms，
  /// 按 30fps 全量灌进去只会把队列塞满、每帧 enqueue 阻塞几百 ms。
  /// 主动限到 ~10fps：拷贝与入队工作量降到 1/3，画面反而更连续。
  private var lastProcessedFrameTime: CFTimeInterval = 0
  /// 182: 因限帧主动跳过的帧数（诊断用）。
  private var pacedSkipCount = 0
  private var frameGeneration = 0
  private var textureCallbackCount = 0
  private var frameInFlightDropCount = 0
  private var throttleDropCount = 0
  /// 进入 PiP 那一刻的 throttle 计数，用来在 DidStop 里证明「PiP 期间零节流」。
  private var throttleDropsAtEnter = 0
  private var enqueuedFrameCount = 0
  private var shownFrameCount = 0
  private var droppedOldFrameCount = 0
  private var directFrameCount = 0
  private var renderFrameCount = 0
  /// Main thread only: a newer frame arrived while `frameInFlight` was busy.
  /// The buffer cannot be retained here (mpv recycles it), so the newest
  /// texture frame is pulled again once the in-flight frame is done.
  private var pendingFrameRequested = false
  /// Main thread only: 在途帧完成后要补的帧是否来自 force（起窗/seek/恢复）。
  /// force 帧绕过去重，避免 seek 后首帧与上一帧同像素时被吞掉。
  private var pendingForceRequest = false
  private var lastTextureCallbackTime: CFTimeInterval = 0
  private var callbackWindowStart: CFTimeInterval = 0
  private var callbackWindowCount = 0
  /// 当前 1s 窗口内被 idle 节流掉的帧数，随 stat-fps 一起落日志。
  private var throttleWindowCount = 0
  /// 供帧健康度窗口：PiP 期间每 5s 一条 `pip-frame-health`。
  /// 独立 Timer 保证「0 fps」也能记录下来，而不是等下一次回调。
  private var healthTimer: Timer?
  private var healthWindowStart: CFTimeInterval = 0
  private var healthCallbackBaseline = 0
  private var healthCopyAttemptBaseline = 0
  private var healthCopyNilBaseline = 0
  private var healthEnqueuedBaseline = 0
  private var healthReplayedBaseline = 0
  /// 累计计数：copyPixelBuffer 尝试 / 返回 nil / hold 旧帧回放。
  /// 前两个只在主线程读写；回放计数在 frameQueue 上算完再回主线程。
  private var copyAttemptCount = 0
  private var copyNilCount = 0
  private var replayedFrameCount = 0
  /// 同帧去重 / flush / 停帧保活计数（主线程）。
  /// sameFrameShown 是「判定为同帧而没有再喂给显示层」的次数，不是重复显示。
  private var sameFrameShownCount = 0
  private var flushShownCount = 0
  private var stallShownCount = 0
  /// 进入 PiP 时的 sameFrameShown 基线，用于 DidStop 统计 PiP 期间增量。
  private var sameFrameShownAtEnter = 0
  /// 画中画 seek 的代数。异步补帧任务只认最新一次 seek，避免连续点
  /// 快进/快退时旧任务在新位置之后又把旧帧拉回来。
  private var seekGeneration = 0
  /// 诊断：PiP 轻量模式。开启时按 PiP 窗口尺寸渲染，而不是源分辨率。
  /// `pipLiteModeRequested` 只在主线程读写，`pipLiteMode` 只在 `frameQueue`
  /// 上读写，避免 copy() 与 update() 竞争。
  private var pipLiteModeRequested = true
  private var pipLiteMode = true
  /// Whether a frame has been enqueued, PiP shows a black window otherwise.
  private var hasFrame = false

  // Accessed on `frameQueue` only.
  private let frameQueue = DispatchQueue(label: "com.example.piliplus.pip.frame")
  private let ciContext = CIContext(options: [
    .workingColorSpace: NSNull(),
    .outputColorSpace: NSNull(),
    .cacheIntermediates: false,
  ])
  private var pool: CVPixelBufferPool?
  private var poolSize = CGSize.zero
  /// Same-format copy pool for the direct-enqueue path (no CoreImage).
  private var directPool: CVPixelBufferPool?
  private var directPoolSize = CGSize.zero
  private var directPoolFormat: OSType = 0
  private var formatDescription: CMVideoFormatDescription?
  /// Last frame that made it into the layer. Its pixel buffer belongs to our
  /// own pool, so it can be re-enqueued while a retarget is waiting for the
  /// new texture's first frame.
  private var lastSurfacePixelBuffer: CVPixelBuffer?
  /// Set once any frame has been enqueued since the current hold started.
  private var replayBlocked = false
  /// Guards `repaintRetainedFrame` from recursing through `enqueue`.
  private var isRepaintingHeldFrame = false
  /// Size of the PiP window in pixels, zero until known.
  private var renderSize = CGSize.zero

  // 像素指纹诊断。PiP 卡在同一帧时，position/声音照常前进，只有 texture
  // 内容不变；这里直接对每帧 source/output 取样校验和，用 identicalRun
  // 证明「到底是不是同一张画面」。以下字段只在 `frameQueue` 上读写。
  private var lastSourceHash: UInt32 = 0
  private var hasSourceHash = false
  private var identicalRun = 0
  private var totalFingerprintFrames = 0
  private var identicalRunsSum = 0
  private var lastOutputHash: UInt32 = 0
  private var hasOutputHash = false
  /// 上一次输出指纹判定；nil 表示还没判过，用于只在 true/false 翻转时补日志。
  private var lastOutputChanged: Bool?
  /// 同帧去重（frameQueue）：上一张真正入队的 source 指纹与入队 PTS。
  /// 像素相同 **且** PTS 仍在连续播放窗口内才算同一帧；seek/时基跳变后
  /// 即使像素相同也必须重新入队，避免吞掉 seek 后的首帧。
  private var lastEnqueuedSourceHash: UInt32 = 0
  private var hasLastEnqueuedSourceHash = false
  private var lastEnqueuedPts: CMTime = .invalid
  /// 连续同帧跳过次数；达到 1/30/300 时各留一条日志。
  private var sameFrameRun = 0
  /// 会话内同帧跳过的总数（frameQueue），verdict 用它和主线程镜像交叉核对。
  private var sameFrameDropTotal = 0
  /// 超过这个 PTS 间隔即使像素相同也保活入队一次，避免静止画面完全不喂帧。
  private static let sameFrameMaxPtsGap = 0.5
  private var verdictWritten = false
  /// 只在兜底渲染尺寸变化时写一次，避免每帧刷屏。
  private var lastFallbackLogSignature = ""

  init(textureId: Int64, sendEvent: @escaping (String, Any?) -> Void) {
    let sourceView = SampleBufferView()
    let displayLayer = sourceView.layer as! AVSampleBufferDisplayLayer
    displayLayer.videoGravity = .resizeAspect
    var timebase: CMTimebase?
    CMTimebaseCreateWithSourceClock(
      allocator: kCFAllocatorDefault,
      sourceClock: CMClockGetHostTimeClock(),
      timebaseOut: &timebase
    )
    // Every sample is marked DisplayImmediately, so frames are shown on
    // arrival instead of on a PTS timeline. Mode: displayImmediately with
    // controlTimebase=nil; the timebase object is kept for the PiP playback
    // delegate (setPlaying / skipByInterval) only.
    displayLayer.controlTimebase = nil

    self.textureId = textureId
    self.sendEvent = sendEvent
    self.sourceView = sourceView
    self.displayLayer = displayLayer
    self.timebase = timebase!
    super.init()
    PipTrace.log(
      "mode: displayImmediately, layerTimebase=nil, timebase=delegate-only "
        + "texture=\(textureId)"
    )
    PipTrace.log("throttle-config: \(Self.throttleConfig)")

    controller = AVPictureInPictureController(
      contentSource: .init(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
    )
    controller.delegate = self
    controller.canStartPictureInPictureAutomaticallyFromInline = false
    possibleObservation = controller.observe(\.isPictureInPicturePossible) {
      [weak self] pipController, _ in
      PipTrace.log(
        "observation: possible=\(pipController.isPictureInPicturePossible) "
          + "active=\(pipController.isPictureInPictureActive)"
      )
      DispatchQueue.main.async { self?.startIfPending() }
    }
    // The video is shown inline again once the app is back in the foreground.
    // Starting PiP also posts foreground notifications, and stopping it is
    // ignored until the scene is active, hence `didActivate` after background.
    observers = [
      NotificationCenter.default.addObserver(
        forName: UIScene.didEnterBackgroundNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        // Also posted while active when PiP stops.
        if UIApplication.shared.applicationState == .background {
          self?.enteredBackground = true
          // Dart 可能已在 inactive 阶段请求过；这里再推一次，确保
          // 「后台才变 possible」的机型也能真正起小窗。
          self?.startIfPending()
        }
      },
      NotificationCenter.default.addObserver(
        forName: UIScene.didActivateNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        // 用户已经回到前台，上次后台请求还没落定就作废；否则稍后
        // isPictureInPicturePossible 回调会把小窗补弹出来。
        if UIApplication.shared.applicationState == .active,
          self.pendingStart, !self.isActive
        {
          self.pendingStart = false
          self.backgroundOnStart = false
          PipTrace.log("didActivate: dropped pending start")
        }
        guard self.enteredBackground else { return }
        self.enteredBackground = false
        if self.controller.isPictureInPictureActive {
          self.stopRequested = true
          self.controller.stopPictureInPicture()
        }
      },
    ]
  }

  /// Places the (hidden) source layer where the player usually is, so the
  /// system's start/stop animation roughly matches the inline video.
  func configure(width: Double, height: Double) {
    guard let window = Self.hostWindow() else {
      PipTrace.log("configure: hostWindow nil -> give up")
      logSurface("attach-miss", reason: "no-window")
      return
    }
    if sourceView.superview !== window {
      // Below the Flutter view: it must be in the window, but not visible.
      window.insertSubview(sourceView, at: 0)
    }
    let aspectRatio = width > 0 && height > 0 ? width / height : 16 / 9
    let bounds = window.bounds
    var size = CGSize(width: bounds.width, height: bounds.width / aspectRatio)
    if size.height > bounds.height {
      size = CGSize(width: bounds.height * aspectRatio, height: bounds.height)
    }
    let y =
      bounds.height > bounds.width
      ? window.safeAreaInsets.top : (bounds.height - size.height) / 2
    sourceView.frame = CGRect(
      x: (bounds.width - size.width) / 2,
      y: y,
      width: size.width,
      height: size.height
    )
    PipTrace.log(
      "configure: side=\(size.width)x\(size.height) inWindow=\(sourceView.superview === window) "
        + "possible=\(controller.isPictureInPicturePossible) hasFrame=\(hasFrame) "
        + "windowCount=\(Self.windowCount()) superview=\(String(describing: sourceView.superview))"
    )
    logSurface("attach", reason: "configure")
    frameAvailable(force: true)
  }

  func update(_ args: [String: Any]) {
    if let lite = args["pipLite"] as? Bool, lite != pipLiteModeRequested {
      pipLiteModeRequested = lite
      frameQueue.async { [weak self] in
        guard let self else { return }
        self.pipLiteMode = lite
        // 尺寸路径变了：丢掉旧 pool，并等 didTransition 重新给出窗口尺寸；
        // 在它回来之前轻量模式用 sourceView.bounds 兜底。
        self.pool = nil
        self.poolSize = .zero
        self.renderSize = .zero
        PipTrace.log("lite-mode: enabled=\(lite)")
        DispatchQueue.main.async { self.frameAvailable(force: true) }
      }
    }
    let position = (args["position"] as? NSNumber)?.int64Value
    let buffering = args["isBuffering"] as? Bool ?? isBuffering
    let durationMs = (args["duration"] as? NSNumber)?.int64Value
    if let value = args["isPlaying"] as? Bool {
      // While a hold timed out the presentation is paused on purpose; a Dart
      // position tick must not silently unpause it. This also covers the
      // terminal stalled state where surfaceHeld has already been cleared.
      // A real pause clears the auto-pause so the hold end will not resume
      // playback later.
      if !holdAutoPaused {
        isPlaying = value
      }
      if !value {
        holdAutoPaused = false
        isPlaying = false
      }
    }
    if let value = args["isBuffering"] as? Bool { isBuffering = value }
    if let value = args["isLive"] as? Bool { isLive = value }
    if let value = durationMs {
      duration = CMTime(value: value, timescale: 1000)
    }
    if let value = (args["speed"] as? NSNumber)?.doubleValue { speed = value }
    PipTrace.log(
      "update: position=\(position.map { String($0) } ?? "nil")ms isPlaying=\(isPlaying) "
        + "isBuffering=\(buffering) speed=\(speed) "
        + "duration=\(durationMs.map { String($0) } ?? "nil")ms"
    )
    if let position {
      let rate = isPlaying && !buffering ? speed : 0
      // 182: 位置和速率都没变时不要再重锚定。
      //
      // diag 里 `update: position=1333ms` 在 2 秒内连发三次，每次都
      // CMTimebaseSetRateAndAnchorTime：时间轴被反复拉回同一时刻，
      // 而 displayLayer 已经按前一锚点排了帧，结果就是层持续
      // 「等一个到不了的时间点」，enqueue 越排越堵（实测 303ms）。
      // 只在真正变化（seek / 暂停 / 变速）时才重锚。
      let changed = position != positionMs || rate != lastTimebaseRate
      positionMs = position
      if changed {
        lastTimebaseRate = rate
        let status = CMTimebaseSetRateAndAnchorTime(
          timebase,
          rate: rate,
          anchorTime: CMTime(value: position, timescale: 1000),
          immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock())
        )
        let timebaseTime = CMTimebaseGetTime(timebase)
        PipTrace.log(
          "timebase: rate=\(rate) time=\(timebaseTime.seconds) status=\(status) "
            + "anchor=\(position)ms"
        )
      }
    }
    controller.invalidatePlaybackState()
  }

  /// Enters PiP and then leaves the app, so that the video only plays in the
  /// PiP window, as on Android where the whole activity becomes the window.
  func start() {
    guard !controller.isPictureInPictureActive else { return }
    beginStart(backgroundOnStart: true)
  }

  /// 显式请求启动画中画，但不再主动把 App 推到后台（用户已经按了 Home）。
  func requestStart() {
    beginStart(backgroundOnStart: false)
  }

  private func beginStart(backgroundOnStart: Bool) {
    guard !controller.isPictureInPictureActive else { return }
    if pipStartRequested {
      PipTrace.log("requestStart: ignored, start already in flight")
      return
    }
    // 同一个退后台过程里 inactive / hidden / paused 会连续触发；只认第一次，
    // 但允许在上一次 2s 兜底放弃后重试。
    if pendingStart {
      PipTrace.log("requestStart: ignored, already pending")
      return
    }
    pendingStart = true
    self.backgroundOnStart = backgroundOnStart
    startFrameHealthTimer()
    PipTrace.log(
      "requestStart: hasFrame=\(hasFrame) autoEnter=\(autoEnter) "
        + "appState=\(UIApplication.shared.applicationState.rawValue) "
        + "possible=\(controller.isPictureInPicturePossible)"
    )
    startIfPending()
    // Give up if PiP doesn't become possible shortly, so a stale request
    // doesn't start PiP unexpectedly later.
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
      guard let self else { return }
      if self.pendingStart {
        self.pendingStart = false
        self.backgroundOnStart = false
        self.stopFrameHealthTimer(emitSnapshot: true)
        self.sendEvent("onStateChanged", ["active": false, "error": "PiP is not possible"])
        self.onStop?()
        return
      }
      // AVKit 既不回调 DidStart 也不回调 failedToStart 时，过渡标记会一直
      // 挂着并挡住后续手动/自动请求；这里只清标记，不碰已激活的小窗。
      if self.pipStartRequested && !self.isActive
        && !self.controller.isPictureInPictureActive
      {
        self.pipStartRequested = false
        PipTrace.log("requestStart: cleared stale pipStartRequested")
      }
      PipTrace.log(
        "requestStart: after 2s active=\(self.isActive) "
          + "pipActive=\(self.controller.isPictureInPictureActive)"
      )
    }
  }

  private func startIfPending() {
    PipTrace.log(
      "startIfPending: pending=\(pendingStart) hasFrame=\(hasFrame) "
        + "possible=\(controller.isPictureInPicturePossible)"
    )
    guard pendingStart, hasFrame, controller.isPictureInPicturePossible else { return }
    pendingStart = false
    pipStartRequested = true
    controller.startPictureInPicture()
  }

  private func updateAutoEnter() {
    // AVKit may start PiP as soon as the app goes to background.
    controller.canStartPictureInPictureAutomaticallyFromInline = autoEnter && hasFrame
  }

  // MARK: Surface continuity

  /// A texture switch must never destroy the PiP surface. Retarget reuses the
  /// exact same controller/layer/view, keeps the last frame visible and only
  /// swaps the id that frames are pulled from.
  func retarget(to newTextureId: Int64, reason: String) {
    let previous = textureId
    guard previous != newTextureId else { return }
    if needsSurfaceHold {
      beginSurfaceHold(reason: "retarget")
    }
    if controller.isPictureInPictureActive || isActive {
      retargetDuringPipCount += 1
    }
    if controller.isPictureInPictureActive {
      retargetDuringVisiblePipCount += 1
    }
    pendingTextureId = nil
    textureId = newTextureId
    // The new texture has not delivered a frame yet. Without this reset both
    // startIfPending() and the background auto-enter path would keep acting on
    // the old texture's "has a frame" state and start PiP on an empty surface.
    // The sameTexture completion branch flips it back once the new source
    // enqueues its first frame.
    hasFrame = false
    updateAutoEnter()
    pendingTeardown = false
    pendingFrameRequested = false
    pendingForceRequest = false
    // New source => new decoder/pixel format. Drop the cached format and
    // pools on the frame queue; makeSampleBuffer recreates them.
    frameQueue.async { [weak self] in
      guard let self else { return }
      self.formatDescription = nil
      self.pool = nil
      self.poolSize = .zero
      self.directPool = nil
      self.directPoolSize = .zero
      self.directPoolFormat = 0
      self.replayBlocked = false
      self.resetSameFrameBaseline()
    }
    PipTrace.log(
      "retarget: \(previous) -> \(newTextureId) reason=\(reason) "
        + "pipActive=\(controller.isPictureInPictureActive) hold=\(surfaceHeld) "
        + "pipRetargets=\(retargetDuringPipCount)"
    )
    logSurface("retarget", reason: reason)
    frameAvailable(force: true)
  }

  /// Called for every texture registration. The current source may be a player
  /// instance that is about to be replaced: keep showing its frames until it
  /// actually unregisters instead of jumping to a texture that may not have a
  /// frame yet (or may belong to an unrelated video).
  func textureRegistered(_ newTextureId: Int64) {
    guard newTextureId != textureId else {
      // The id we already retargeted to has just become registered. A
      // retarget can happen before the engine finishes registering the new
      // texture, in which case the force frame was dropped; pull it again.
      guard needsSurfaceHold else { return }
      PipTrace.log(
        "pip-surface: source-registered texture=\(newTextureId) "
          + "pipActive=\(controller.isPictureInPictureActive) hold=\(surfaceHeld)"
      )
      logSurface("source-registered", reason: "texture-registered")
      frameAvailable(force: true)
      return
    }
    guard wantsSurfaceSource else { return }
    if TextureTracker.texture(for: textureId) != nil && !surfaceHeld {
      pendingTextureId = newTextureId
      PipTrace.log(
        "pip-surface: defer-retarget old=\(textureId) new=\(newTextureId) "
          + "old-alive=YES"
      )
      logSurface("defer-retarget", reason: "old-alive")
      return
    }
    pendingTextureId = nil
    PipTrace.log(
      "pip-surface: auto-retarget on texture-registered \(textureId) -> \(newTextureId)"
    )
    retarget(to: newTextureId, reason: "texture-registered")
  }

  /// Called when the engine unregisters a texture. If it was the current PiP
  /// source, hold the last frame instead of letting the surface go empty.
  func textureUnregistered(_ unregisteredId: Int64) {
    // The engine calls this before the id actually leaves its registry, so a
    // `sourceAlive=YES` on the hold-start line right after this one only means
    // "not removed yet", not "still usable". This line makes that explicit.
    PipTrace.log(
      "pip-surface: source-unregister texture=\(unregisteredId) current=\(textureId) "
        + "pipActive=\(controller.isPictureInPictureActive ? "YES" : "NO") "
        + "hold=\(surfaceHeld ? "YES" : "NO")"
    )
    if pendingTextureId == unregisteredId {
      pendingTextureId = nil
      PipTrace.log(
        "pip-surface: dropped pending texture=\(unregisteredId) (unregistered)"
      )
    }
    guard unregisteredId == textureId else { return }
    if needsSurfaceHold {
      beginSurfaceHold(reason: "texture-unregistered")
    }
    adoptPendingTexture(reason: "texture-unregistered")
  }

  /// Switch to a texture that registered while the old source was still
  /// alive. Only called once the old source is gone, so there is no surface
  /// to steal and no frame source to abandon.
  private func adoptPendingTexture(reason: String) {
    guard let pending = pendingTextureId, pending != textureId,
      TextureTracker.texture(for: pending) != nil
    else { return }
    pendingTextureId = nil
    PipTrace.log(
      "pip-surface: adopt pending texture=\(pending) reason=\(reason)"
    )
    retarget(to: pending, reason: reason)
  }

  /// PiP 窗口正在显示，或 surface 正 hold 着最后一帧：此时源纹理一旦换新，
  /// 必须跟着 retarget，否则 session 会一直停在已 unregister 的旧 id 上，
  /// 窗口只剩 hold 的最后一帧（有声无画）。
  var pipActiveOrHolding: Bool {
    controller.isPictureInPictureActive || surfaceHeld
  }

  /// A source is wanted now, or will be wanted as soon as the app backgrounds.
  /// Foreground arming alone is not enough: adopting an arbitrary texture
  /// registration there could steal the surface from an unrelated widget.
  private var wantsSurfaceSource: Bool {
    isActive || pipActiveOrHolding || pendingStart || pipStartRequested
      || (autoEnter && UIApplication.shared.applicationState != .active)
  }

  private var needsSurfaceHold: Bool {
    isActive || controller.isPictureInPictureActive || pipStartRequested
      || (autoEnter && UIApplication.shared.applicationState != .active)
  }

  /// Entered again with the same texture: frames should already flow; release
  /// any hold and auto-resume playback if the hold had paused it.
  func releaseSurfaceHold(reason: String) {
    // An explicit enter for the current texture means the surface is wanted,
    // but only if the engine still owns that id. A dead id must not clear the
    // deferred teardown: there would be no source left behind the window.
    guard TextureTracker.texture(for: textureId) != nil else {
      textureUnregistered(textureId)
      return
    }
    pendingTeardown = false
    endSurfaceHold(reason: reason)
  }

  /// Dispose of the controller only when no PiP surface would disappear.
  func deferTeardownForDispose() -> Bool {
    // A rebuild that replaces the player (auto-recover / proactive) tears the
    // controller down and leaves PiP with audio but no pixels. Leaving the
    // video page also disposes the player, but Dart calls disableAutoEnter
    // first on that path, so the two are distinguishable: no surface means
    // nothing to lose, and an already-disarmed session in the foreground is a
    // deliberate page exit that must still close the window.
    guard isActive || controller.isPictureInPictureActive else { return false }
    let background = UIApplication.shared.applicationState != .active
    guard background || autoEnter else { return false }
    pendingTeardown = true
    PipTrace.log(
      "dispose: deferred pendingTeardown=YES "
        + "pipActive=\(controller.isPictureInPictureActive) hold=\(surfaceHeld) "
        + "background=\(background) autoEnter=\(autoEnter)"
    )
    logSurface("dispose-deferred", reason: "pip-active")
    return true
  }

  /// C57 regression guard: disarm may arrive while a start is still pending.
  /// Drop that pending start, but never touch an already visible window.
  func noteAutoEnterDisabled() {
    guard !isActive, !controller.isPictureInPictureActive else { return }
    if pendingStart {
      PipTrace.log("disableAutoEnter: dropped pending start")
    }
    if pipStartRequested {
      // startPictureInPicture() is in flight but there is no visible surface
      // yet. Cancel it, otherwise AVKit can still pop the window after the app
      // is back in the foreground (C57).
      PipTrace.log("disableAutoEnter: cancelling in-flight start")
      stopRequested = true
      controller.stopPictureInPicture()
      pipStartRequested = false
    }
    pendingStart = false
    backgroundOnStart = false
  }

  private func beginSurfaceHold(reason: String) {
    guard !surfaceHeld else { return }
    surfaceHeld = true
    holdRetryCount = 0
    surfaceEpoch &+= 1
    let token = surfaceEpoch
    // Allow the retained frame to be replayed until the new source lands one.
    frameQueue.async { [weak self] in
      self?.replayBlocked = false
    }
    PipTrace.log(
      "pip-surface: hold start texture=\(textureId) reason=\(reason) "
        + "pipActive=\(controller.isPictureInPictureActive)"
    )
    logSurface("hold-start", reason: reason)
    scheduleHoldTick(token: token)
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdTimeout) { [weak self] in
      guard let self, self.surfaceEpoch == token, self.surfaceHeld else { return }
      self.pauseForHoldTimeout(reason: reason)
    }
  }

  /// Ends a hold and resumes playback when the hold auto-paused it.
  /// `holdAutoPaused` survives the terminal stalled state (where
  /// `surfaceHeld` has already been cleared), so the first frame from the new
  /// source still resumes the presentation instead of leaving PiP paused.
  private func endSurfaceHold(reason: String) {
    guard surfaceHeld || holdAutoPaused else { return }
    let wasAutoPaused = holdAutoPaused
    surfaceHeld = false
    holdAutoPaused = false
    surfaceEpoch &+= 1
    logSurface("hold-end", reason: reason)
    if wasAutoPaused {
      resumePlaybackAfterHold(reason: reason)
    }
  }

  /// Ends a hold without resuming (PiP stopped / session is going away).
  private func cancelSurfaceHold(reason: String) {
    pendingTextureId = nil
    guard surfaceHeld || holdAutoPaused else { return }
    surfaceHeld = false
    holdAutoPaused = false
    surfaceEpoch &+= 1
    logSurface("hold-cancel", reason: reason)
  }

  /// Re-enqueue the retained frame every second while holding so the display
  /// layer never runs dry during a slow rebuild. Skips once any frame landed
  /// after the hold began (replayBlocked is frame-queue confined).
  private func scheduleHoldTick(token: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self, self.surfaceEpoch == token, self.surfaceHeld else { return }
      // Capture on main; textureId may be retargeted while this runs.
      let sourceTextureId = self.textureId
      self.frameQueue.async { [weak self] in
        guard let self, !self.replayBlocked else { return }
        self.replayHeldFrame(textureId: sourceTextureId)
      }
      self.scheduleHoldTick(token: token)
    }
  }

  /// Must run on frameQueue.
  private func replayHeldFrame(textureId: Int64) {
    guard let pixelBuffer = lastSurfacePixelBuffer else { return }
    var stage = "hold-replay"
    guard
      let sampleBuffer = makeSampleBuffer(
        pixelBuffer,
        stage: &stage,
        verbose: false
      ),
      enqueue(sampleBuffer, stage: &stage, verbose: false)
    else { return }
    PipTrace.log(
      "pip-surface: replayed held frame texture=\(textureId) size="
        + "\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer))"
    )
    DispatchQueue.main.async { [weak self] in
      self?.replayedFrameCount += 1
      self?.stallShownCount += 1
    }
  }

  /// A `flush()` leaves the display layer with no samples. If the replacement
  /// frame is rejected, or the source is frozen and delivers nothing, the PiP
  /// window would stay blank until something else repaints it. Re-enqueue the
  /// last known frame so the surface never goes empty.
  /// Must run on frameQueue.
  private func repaintRetainedFrame(reason: String) {
    guard !isRepaintingHeldFrame, let pixelBuffer = lastSurfacePixelBuffer else {
      return
    }
    isRepaintingHeldFrame = true
    defer { isRepaintingHeldFrame = false }
    var stage = "flush-repaint"
    guard
      let sampleBuffer = makeSampleBuffer(pixelBuffer, stage: &stage, verbose: false),
      enqueue(sampleBuffer, stage: &stage, verbose: false)
    else {
      PipTrace.log(
        "pip-surface: repaint-held failed reason=\(reason) stage=\(stage)"
      )
      return
    }
    PipTrace.log(
      "pip-surface: repaint-held reason=\(reason) size="
        + "\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer))"
    )
  }

  /// Fallback B: if a rebuild really is needed and takes too long, pause the
  /// PiP presentation instead of leaving a live window with no fresh pixels.
  /// The media keeps decoding so the new texture can still deliver its first
  /// frame; the window resumes as soon as that frame lands.
  private func pauseForHoldTimeout(reason: String) {
    guard surfaceHeld else { return }
    stallShownCount += 1
    holdRetryCount += 1
    let hasSource = TextureTracker.texture(for: textureId) != nil
    logSurface(
      "hold-timeout",
      reason: "\(reason) attempt=\(holdRetryCount) source=\(hasSource ? "YES" : "NO")"
    )
    if hasSource {
      // The new texture may have registered without ever delivering a frame
      // callback. Pull from it again before parking the presentation.
      seekGeneration &+= 1
      requestFramesAfterReset(generation: seekGeneration)
    } else {
      // The engine already dropped this id; there is nothing to pull until a
      // new texture registers, so keep the last frame visible and retry.
      logSurface("source-gone", reason: "hold-timeout")
    }
    if isPlaying {
      holdAutoPaused = true
      isPlaying = false
      let status = CMTimebaseSetRate(timebase, rate: 0)
      controller.invalidatePlaybackState()
      PipTrace.log(
        "pip-surface: paused presentation after hold timeout reason=\(reason) "
          + "status=\(status)"
      )
    }
    guard holdRetryCount < Self.maxHoldRetries else {
      // Terminal, bounded state: keep the last frame in the layer instead of
      // invalidating the controller. Keep holdAutoPaused so the first frame
      // from the recovered source auto-resumes the presentation; only the
      // hold ticker stops here.
      surfaceHeld = false
      surfaceEpoch &+= 1
      logSurface(
        "hold-stalled",
        reason: "no-frame-after-\(holdRetryCount)-attempts "
          + "autoPaused=\(holdAutoPaused ? "YES" : "NO")"
      )
      return
    }
    let token = surfaceEpoch
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdRetryInterval) { [weak self] in
      guard let self, self.surfaceEpoch == token, self.surfaceHeld else { return }
      self.pauseForHoldTimeout(reason: reason)
    }
  }

  private func resumePlaybackAfterHold(reason: String) {
    guard !surfaceHeld else { return }
    isPlaying = true
    resetTimebase(targetMs: max(0, positionMs), reason: "hold-resume")
    controller.invalidatePlaybackState()
    sendEvent("setPlaying", true)
    seekGeneration &+= 1
    requestFramesAfterReset(generation: seekGeneration)
    logSurface("hold-resume", reason: reason)
  }

  /// Diagnostics for the 15PM "PiP window has no pixels" case. Must run on
  /// the main thread because it reads the layer/view geometry.
  private func logSurface(_ event: String, reason: String) {
    let layerSize = displayLayer.bounds.size
    var ready: Bool
    var requiresFlush: Bool
    var rendererStatus = "n/a"
    if #available(iOS 17.0, *) {
      let renderer = displayLayer.sampleBufferRenderer
      ready = renderer.isReadyForMoreMediaData
      requiresFlush = renderer.requiresFlushToResumeDecoding
      rendererStatus = "\(renderer.status.rawValue)"
    } else {
      ready = displayLayer.isReadyForMoreMediaData
      requiresFlush = displayLayer.requiresFlushToResumeDecoding
    }
    let layerError = displayLayer.error.map { "\($0)" } ?? "nil"
    let pending = pendingTextureId.map { String($0) } ?? "nil"
    let sourceAlive = TextureTracker.texture(for: textureId) != nil ? "YES" : "NO"
    PipTrace.log(
      "pip-surface: event=\(event) texture=\(textureId) "
        + "layer=\(Int(layerSize.width))x\(Int(layerSize.height)) "
        + "view=\(Int(sourceView.bounds.width))x\(Int(sourceView.bounds.height)) "
        + "attached=\(displayLayer.superlayer != nil ? "YES" : "NO") "
        + "inWindow=\(sourceView.superview != nil ? "YES" : "NO") "
        + "hasPixelBuffer=\(hasRetainedSurfaceFrame ? "YES" : "NO") "
        + "retainedFrame=\(retainedSurfaceFrameWidth)x\(retainedSurfaceFrameHeight) "
        + "hasPixelBufferSemantics=last-enqueued "
        + "sourceAlive=\(sourceAlive) pending=\(pending) "
        + "layerStatus=\(displayLayer.status.rawValue) rendererStatus=\(rendererStatus) "
        + "requiresFlush=\(requiresFlush) "
        + "ready=\(ready) layerError=\(layerError) "
        + "ios=\(UIDevice.current.systemVersion) "
        + "pipActive=\(controller.isPictureInPictureActive ? "YES" : "NO") "
        + "hold=\(surfaceHeld ? "YES" : "NO") "
        + "holdAutoPaused=\(holdAutoPaused ? "YES" : "NO") "
        + "retargetsDuringPip=\(retargetDuringPipCount) "
        + "retargetsDuringVisiblePip=\(retargetDuringVisiblePipCount) "
        + "reason=\(reason)"
    )
  }

  func invalidate() {
    stopFrameHealthTimer(emitSnapshot: true)
    logSurface("detach-begin", reason: "invalidate")
    cancelSurfaceHold(reason: "invalidate")
    pendingStart = false
    pipStartRequested = false
    pendingFrameRequested = false
    pendingForceRequest = false
    backgroundOnStart = false
    pendingTeardown = false
    possibleObservation?.invalidate()
    observers.forEach(NotificationCenter.default.removeObserver)
    controller.delegate = nil
    if controller.isPictureInPictureActive {
      controller.stopPictureInPicture()
    }
    if isActive {
      isActive = false
      sendEvent("onStateChanged", ["active": false])
    }
    hasRetainedSurfaceFrame = false
    retainedSurfaceFrameWidth = 0
    retainedSurfaceFrameHeight = 0
    pendingTextureId = nil
    // The content source retains its playback delegate (`self`).
    controller.contentSource = nil
    sourceView.removeFromSuperview()
    logSurface("detach-done", reason: "invalidate")
    PipTrace.log(
      "summary: isActive=\(isActive) textureCallbacks=\(textureCallbackCount) "
        + "frameInFlightDrops=\(frameInFlightDropCount) "
        + "throttleDrops=\(throttleDropCount) enqueued=\(enqueuedFrameCount) "
        + "shown=\(shownFrameCount) droppedOld=\(droppedOldFrameCount) "
        + "direct=\(directFrameCount) render=\(renderFrameCount) "
        + "copyAttempts=\(copyAttemptCount) copyNil=\(copyNilCount) "
        + "replayed=\(replayedFrameCount) pacedSkip=\(pacedSkipCount) "
        + "sameFrameShown=\(sameFrameShownCount) flushShown=\(flushShownCount) "
        + "stallShown=\(stallShownCount) "
        + "idleMs=\(Int(Self.idleFrameInterval * 1000)) throttlePct=\(throttlePct)"
    )
    // 同步在 frameQueue 上取快照：tearDown() 随后会把 session 置空，
    // 异步闭包可能已经拿不到统计值。
    frameQueue.sync { writeVerdictIfNeeded() }
  }

  // MARK: Frame health

  /// 开始 PiP 供帧健康度采样。重复调用只保留第一个窗口。
  private func startFrameHealthTimer() {
    guard healthTimer == nil else { return }
    let now = CACurrentMediaTime()
    healthWindowStart = now
    healthCallbackBaseline = textureCallbackCount
    healthCopyAttemptBaseline = copyAttemptCount
    healthCopyNilBaseline = copyNilCount
    healthEnqueuedBaseline = enqueuedFrameCount
    healthReplayedBaseline = replayedFrameCount
    healthTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) {
      [weak self] _ in
      self?.logFrameHealth()
    }
    PipTrace.log(
      "pip-frame-health: timer start texture=\(textureId) "
        + "callbacks=\(textureCallbackCount)"
    )
  }

  /// 停止采样；`emitSnapshot` 为真时先把当前窗口落一行，便于对照起止。
  private func stopFrameHealthTimer(emitSnapshot: Bool = false) {
    if emitSnapshot { logFrameHealth() }
    healthTimer?.invalidate()
    healthTimer = nil
    healthWindowStart = 0
  }

  /// 输出最近一个窗口的帧率与两类「假帧」占比。
  ///
  /// - frameAvailablePerSec：原生收到多少次 `textureFrameAvailable`；
  /// - copyPixelBufferNilRatio：取帧尝试中拿到 nil 的比例；
  /// - replayedFrameRatio：喂给小窗的帧里 hold 旧帧回放占多少。
  private func logFrameHealth() {
    guard healthWindowStart > 0 else { return }
    let now = CACurrentMediaTime()
    let elapsed = max(0.001, now - healthWindowStart)
    let callbacks = textureCallbackCount - healthCallbackBaseline
    let attempts = copyAttemptCount - healthCopyAttemptBaseline
    let nils = copyNilCount - healthCopyNilBaseline
    let fresh = enqueuedFrameCount - healthEnqueuedBaseline
    let replays = replayedFrameCount - healthReplayedBaseline
    let fps = Double(callbacks) / elapsed
    let nilRatio = attempts > 0 ? Double(nils) / Double(attempts) : 0
    let fed = fresh + replays
    let replayRatio = fed > 0 ? Double(replays) / Double(fed) : 0
    PipTrace.log(
      "pip-frame-health: frameAvailablePerSec="
        + String(format: "%.1f", fps)
        + " copyPixelBufferNilRatio="
        + String(format: "%.2f", nilRatio)
        + " replayedFrameRatio="
        + String(format: "%.2f", replayRatio)
        + " callbacks=\(callbacks) copyAttempts=\(attempts) copyNil=\(nils) "
        + "freshEnqueued=\(fresh) replayed=\(replays) "
        + "droppedOld=\(droppedOldFrameCount) enqueuedTotal=\(enqueuedFrameCount) "
        + "sameFrameShown=\(sameFrameShownCount) flushShown=\(flushShownCount) "
        + "stallShown=\(stallShownCount) "
        + "hold=\(surfaceHeld ? "YES" : "NO") "
        + "pipActive=\(controller.isPictureInPictureActive ? "YES" : "NO")"
    )
    logSurface("health", reason: "frame-health")
    healthWindowStart = now
    healthCallbackBaseline = textureCallbackCount
    healthCopyAttemptBaseline = copyAttemptCount
    healthCopyNilBaseline = copyNilCount
    healthEnqueuedBaseline = enqueuedFrameCount
    healthReplayedBaseline = replayedFrameCount
  }

  // MARK: Frames

  /// Must be called on the main thread.
  func frameAvailable(force: Bool = false) {
    let callbackTime = CACurrentMediaTime()
    textureCallbackCount += 1
    if lastTextureCallbackTime > 0 {
      let gapMs = Int((callbackTime - lastTextureCallbackTime) * 1000)
      if gapMs > 200 {
        PipTrace.log(
          "callback-gap: gapMs=\(gapMs) callbacks=\(textureCallbackCount)"
        )
      }
    }
    lastTextureCallbackTime = callbackTime
    if callbackWindowStart == 0 {
      callbackWindowStart = callbackTime
    }
    callbackWindowCount += 1
    let windowMs = (callbackTime - callbackWindowStart) * 1000
    if windowMs >= 1000 {
      let fps = Double(callbackWindowCount) * 1000 / windowMs
      PipTrace.log(
        "stat-fps: callbacks=\(callbackWindowCount) windowMs=\(Int(windowMs)) "
          + "fps=\(String(format: "%.1f", fps)) "
          + "throttleDrops=\(throttleWindowCount) throttlePct=\(throttlePct) "
          + "sameFrameShown=\(sameFrameShownCount) "
          + "flushShown=\(flushShownCount) stallShown=\(stallShownCount) "
          + "idleMs=\(Int(Self.idleFrameInterval * 1000))"
      )
      callbackWindowStart = callbackTime
      callbackWindowCount = 0
      throttleWindowCount = 0
    }
    guard let texture = TextureTracker.texture(for: textureId) else {
      // 这里返回意味着 textureId 对不上：画中画永远拿不到帧。
      PipTrace.log("frameAvailable: no texture for id=\(textureId) (this is fatal)")
      return
    }
    // 141: 前台正常播放（App active、未进/未请求 PiP、也非自动进小窗的过渡态）时
    // 不再向 PiP surface 供帧。此时小窗没显示，每帧 `copyPixelBuffer` 把 720×1280
    // BGRA（6S 上单帧实测可达 117ms）拷一份只是白白抢 GPU/主线程，是前台 vo 丢帧
    // 的合成负担。预热用的 surface/layer 仍保留（Home→小窗照旧秒进不黑），只是不再
    // 逐帧拷贝；真进 PiP（inactive/后台、requestStart、或已 active）时下面的判定自然
    // 放行，PiP 启动路径也会用 force:true 取首帧兜底。
    if !force,
      !isActive,
      !controller.isPictureInPictureActive,
      !pendingStart,
      !pipStartRequested,
      !(autoEnter && UIApplication.shared.applicationState != .active) {
      return
    }
    let now = CACurrentMediaTime()
    if !force && shouldThrottleForIdle(now: now) {
      throttleDropCount += 1
      throttleWindowCount += 1
      return
    }
    lastFrameTime = now
    if frameInFlight {
      // latest-wins: remember that a newer frame is waiting; the old pending
      // frame is superseded and never rendered.
      if pendingFrameRequested {
        droppedOldFrameCount += 1
      }
      pendingFrameRequested = true
      pendingForceRequest = pendingForceRequest || force
      return
    }
    // 182: lite 模式主动限帧。放在 copyAttemptCount 之前，
    // 跳过的帧不付拷贝/入队成本（这两项合计 170~420ms/帧）。
    // 非 lite（前台全屏/正常 PiP 源）不限，保持原行为。
    // pipLiteMode 只在 frameQueue 读写，这里在主线程，必须用 requested 镜像。
    if pipLiteModeRequested, !force {
      let elapsed = now - lastProcessedFrameTime
      if lastProcessedFrameTime > 0, elapsed < Self.liteFrameInterval {
        pacedSkipCount += 1
        return
      }
    }
    lastProcessedFrameTime = now
    copyAttemptCount += 1
    // 181: copyPixelBuffer 本身在 6S 上单帧实测可达 117ms（见上方 141 注释），
    // 之前它就在主线程上同步跑，直接造成 main-stack 里的
    // semaphore_timedwait_trap / __psynch_cvwait 长阻塞。
    // 现在取帧搬进 frameQueue，主线程只跑状态机。
    process(texture, force: force)
  }

  /// 只有「还没进 PiP 的预热阶段」才限速，且上限是 ~30fps。
  ///
  /// 不能只看自己的 `isActive`：自动进入画中画时 delegate 回调可能滞后，
  /// 甚至整段丢失，一旦漏置位就会把整个 PiP 期间都按 idle 节流（实测
  /// throttleDrops 占到 87%）。所以这里同时采信 AVKit 的
  /// `isPictureInPictureActive`，任一为真都视为已经在出小窗。
  /// 即便这里仍漏判，1/30s 的间隔也只会退到 ~30fps，不会再出现 0.3-2.6fps。
  private func shouldThrottleForIdle(now: CFTimeInterval) -> Bool {
    if isActive || controller.isPictureInPictureActive { return false }
    // 正在启动 / 已 arm 且 App 已退后台：PiP 马上要显示，这一段必须满帧，
    // 连 ~30fps 的限速也不加，否则起小窗的动画和首帧都会明显卡。
    if pendingStart || pipStartRequested { return false }
    if autoEnter && UIApplication.shared.applicationState != .active {
      return false
    }
    return now - lastFrameTime < Self.idleFrameInterval - Self.idleFrameTolerance
  }

  /// 会话累计节流占比（%）。两个计数都只在主线程读写。
  private var throttlePct: Int {
    guard textureCallbackCount > 0 else { return 0 }
    return Int((Double(throttleDropCount) * 100 / Double(textureCallbackCount)).rounded())
  }

  /// Runs one frame on `frameQueue`. Must be called on the main thread.
  ///
  /// 181: 入参从「已取好的 CVPixelBuffer」改成「FlutterTexture」，
  /// 取帧（copyPixelBuffer，6S 上可达 117ms）移进 frameQueue 执行，
  /// 主线程只负责状态机与计数，不再被纹理取帧卡住。
  private func process(_ texture: FlutterTexture, force: Bool = false) {
    // 181: phase 标在后台队列内部设置/清除——取帧已搬到 frameQueue，
    // 若还留在主线程，函数一返回就写成 idle，main-stall 归因就失准了。
    frameInFlight = true
    frameInFlightSince = CACurrentMediaTime()
    frameGeneration &+= 1
    let generation = frameGeneration
    // Captured on main: if a retarget happens while this frame is in flight,
    // its content belongs to the previous texture and must not end the hold.
    let sourceTextureId = textureId
    // didTransitionToRenderSize 在部分机型上一直给 0；轻量模式退化为
    // 按 sourceView 的视频区域尺寸渲染，避免每帧按源分辨率做 NV12→BGRA。
    // bounds 为 0 时依次退到父视图 / 宿主窗口，全部取不到才放弃缩放。
    let fallbackRenderSize = Self.fallbackRenderSize(for: sourceView)
    // A blocked copy/render/enqueue would otherwise leave the flag set and
    // silently drop every later frame without a trace.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      guard let self, self.frameInFlight, self.frameGeneration == generation else {
        return
      }
      let stuckMs = Int((CACurrentMediaTime() - self.frameInFlightSince) * 1000)
      self.frameInFlight = false
      PipTrace.log("watchdog: frameInFlight cleared after \(stuckMs)ms")
      self.startPendingFrame()
    }
    // The source buffer is reused by mpv a few frames later, so it is copied
    // (and downscaled if needed) instead of being handed to the layer as is.
    // isActive 只在主线程读写，先在这里快照，别在 frameQueue 上裸读。
    let active = isActive
    frameQueue.async { [weak self] in
      guard let self else { return }
      PipTrace.setPhase("pip-copy")
      defer { PipTrace.setPhase("idle") }
      // 181: 取帧在后台队列做。失败要把 frameInFlight 放回主线程清掉，
      // 否则看门狗会等满 1s 才恢复，期间丢帧。
      guard let source = texture.copyPixelBuffer()?.takeRetainedValue() else {
        DispatchQueue.main.async {
          guard self.frameGeneration == generation else { return }
          self.copyNilCount += 1
          self.frameInFlight = false
          PipTrace.log(
            "frameAvailable: copyPixelBuffer returned nil for id=\(self.textureId)"
          )
          self.startPendingFrame()
        }
        return
      }
      var stage = "copy"
      var enqueued = false
      var direct = false
      // 逐帧三连日志每 60 帧采样一次；异常日志（copy-slow / 失败分支）不降频。
      let verbose = PipTrace.shouldLogFrame()
      let sourceFormat = CVPixelBufferGetPixelFormatType(source)
      let sourceHash = self.pixelFingerprint(source)
      let framePts = CMTimebaseGetTime(self.timebase)
      // 同帧去重：像素指纹 + PTS 双判据。force 帧（起窗/seek/恢复/换源）
      // 直接放行；普通帧在复制前就能判定重复，省掉整帧拷贝与入队。
      if !force, let sourceHash,
        let sameFrameDelta = self.sameFrameDelta(hash: sourceHash, pts: framePts)
      {
        self.sameFrameDropTotal += 1
        self.sameFrameRun += 1
        let run = self.sameFrameRun
        if run == 1 || run == 30 || run == 300 {
          PipTrace.log(
            "same-frame: skipped run=\(run) hash=\(String(format: "%08X", sourceHash)) "
              + "ptsDeltaMs=\(Int((sameFrameDelta * 1000).rounded())) "
              + "active=\(active ? "YES" : "NO")"
          )
        }
        DispatchQueue.main.async {
          guard self.frameGeneration == generation else { return }
          self.sameFrameShownCount += 1
          self.frameInFlight = false
          self.startPendingFrame()
        }
        return
      }
      self.sameFrameRun = 0
      let contentChanged: Bool
      if let sourceHash {
        contentChanged =
          !self.hasLastEnqueuedSourceHash || sourceHash != self.lastEnqueuedSourceHash
      } else {
        contentChanged = true
      }
      // 同帧去重跳过的帧不再喂给 stale 检测，否则 identicalRuns 会继续累加。
      if contentChanged {
        self.recordSourceFingerprint(hash: sourceHash, active: active)
      }
      let pixelBuffer: CVPixelBuffer?
      // 179: 轻量模式(PiP 小窗)下绝不原尺寸直拷。
      // 旧实现 BGRA 走 copyDirect 原尺寸 memcpy 1920x1080x4≈8MB/帧，
      // 6S 上单帧 100~414ms（diag 实锤 copy-slow），和微读抢 CPU 时更狠。
      // 小窗只需要窗口像素，先降采样再拷，拷贝量按窗口尺寸掉一个数量级。
      let liteDownscale = self.pipLiteMode
        && Self.isDisplayableFormat(sourceFormat)
        && Self.needsDownscale(
          width: CVPixelBufferGetWidth(source),
          height: CVPixelBufferGetHeight(source),
          target: self.downscaleTarget(fallback: fallbackRenderSize)
        )
      if liteDownscale,
        let scaled = self.downscaleCopy(
          source,
          target: self.downscaleTarget(fallback: fallbackRenderSize),
          stage: &stage
        )
      {
        // 179: 小窗只要窗口像素，先降采样再交给显示层，不再整帧 1080p 拷。
        pixelBuffer = scaled
        direct = true
      } else if Self.isDisplayableFormat(sourceFormat),
        let directCopy = self.copyDirect(source, stage: &stage, verbose: verbose)
      {
        pixelBuffer = directCopy
        direct = true
      } else {
        pixelBuffer = self.copy(
          source,
          fallbackRenderSize: fallbackRenderSize,
          stage: &stage,
          verbose: verbose
        )
      }
      if verbose {
        PipTrace.log(
          "direct-enqueue: pixfmt=\(Self.pixelFormatName(sourceFormat)) "
            + "skipRender=\(direct ? "YES" : "NO") "
            + "src=\(CVPixelBufferGetWidth(source))x\(CVPixelBufferGetHeight(source))"
        )
      }
      var enqueuedWidth = 0
      var enqueuedHeight = 0
      if let pixelBuffer,
        let sampleBuffer = self.makeSampleBuffer(
          pixelBuffer,
          pts: framePts,
          stage: &stage,
          verbose: verbose
        )
      {
        enqueued = self.enqueue(sampleBuffer, stage: &stage, verbose: verbose)
        if enqueued {
          // Own pool buffer, safe to keep and replay while retargeting.
          self.lastSurfacePixelBuffer = pixelBuffer
          self.replayBlocked = true
          enqueuedWidth = CVPixelBufferGetWidth(pixelBuffer)
          enqueuedHeight = CVPixelBufferGetHeight(pixelBuffer)
          if let sourceHash {
            self.lastEnqueuedSourceHash = sourceHash
            self.hasLastEnqueuedSourceHash = true
            self.lastEnqueuedPts = framePts
          } else {
            // 指纹拿不到时不能拿旧基线继续比，否则下一帧可能被误判同帧。
            self.hasLastEnqueuedSourceHash = false
          }
        }
      }
      let layerStatus = self.displayLayer.status.rawValue
      let ready = self.displayLayer.isReadyForMoreMediaData
      if verbose {
        PipTrace.log(
          "frame: enqueued=\(enqueued) stage=\(stage) direct=\(direct ? "YES" : "NO") "
            + "layerStatus=\(layerStatus) "
            + "ready=\(ready) size=\(CVPixelBufferGetWidth(source))x"
            + "\(CVPixelBufferGetHeight(source))"
        )
      }
      DispatchQueue.main.async {
        guard self.frameGeneration == generation else {
          // A newer generation already owns frameInFlight (watchdog or a new
          // texture). Touching it here would let two frames render at once,
          // so just drop this stale completion.
          return
        }
        let sameTexture = self.textureId == sourceTextureId
        self.frameInFlight = false
        if enqueued {
          self.enqueuedFrameCount += 1
          self.shownFrameCount += 1
          self.hasRetainedSurfaceFrame = true
          self.retainedSurfaceFrameWidth = enqueuedWidth
          self.retainedSurfaceFrameHeight = enqueuedHeight
        }
        if direct {
          self.directFrameCount += 1
        } else {
          self.renderFrameCount += 1
        }
        if enqueued && sameTexture && !self.hasFrame {
          self.hasFrame = true
          self.updateAutoEnter()
          self.startIfPending()
        }
        if enqueued && sameTexture {
          self.endSurfaceHold(reason: "first-frame")
        }
        self.startPendingFrame()
      }
    }
  }

  /// Main thread only. Picks up the newest frame that arrived while busy.
  private func startPendingFrame() {
    guard pendingFrameRequested else { return }
    pendingFrameRequested = false
    let force = pendingForceRequest
    pendingForceRequest = false
    // Pull the current texture buffer instead of holding on to the frame that
    // was pending: mpv reuses that buffer, so its contents may already be
    // overwritten by the time the previous frame finishes.
    guard let texture = TextureTracker.texture(for: textureId) else {
      return
    }
    copyAttemptCount += 1
    // 181: 同上，取帧不再压主线程。
    process(texture, force: force)
  }

  private func copy(
    _ source: CVPixelBuffer,
    fallbackRenderSize: CGSize,
    stage: inout String,
    verbose: Bool
  ) -> CVPixelBuffer? {
    let started = CFAbsoluteTimeGetCurrent()
    let sourceWidth = Double(CVPixelBufferGetWidth(source))
    let sourceHeight = Double(CVPixelBufferGetHeight(source))
    var sizeMs = 0.0
    var poolMs = 0.0
    var pixelBufferMs = 0.0
    var renderMs = 0.0
    var outputWidth = 0
    var outputHeight = 0
    defer {
      let totalMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
      let details =
        "totalMs=\(totalMs) sizeMs=\(Int(sizeMs)) poolMs=\(Int(poolMs)) "
        + "pixelBufferMs=\(Int(pixelBufferMs)) renderMs=\(Int(renderMs)) "
        + "src=\(Int(sourceWidth))x\(Int(sourceHeight)) "
        + "out=\(outputWidth)x\(outputHeight) lite=\(pipLiteMode ? 1 : 0)"
      if verbose {
        PipTrace.log("copy-timing: \(details)")
      }
      let stages: [(String, Double)] = [
        ("size", sizeMs),
        ("pool", poolMs),
        ("pixelBuffer", pixelBufferMs),
        ("render", renderMs),
      ]
      for (name, ms) in stages where ms > 30 {
        PipTrace.log("copy-slow: stage=\(name) ms=\(Int(ms)) \(details)")
      }
    }

    stage = "size"
    guard sourceWidth > 0, sourceHeight > 0 else {
      PipTrace.log(
        "copy: zero source size \(CVPixelBufferGetWidth(source))x"
          + "\(CVPixelBufferGetHeight(source))"
      )
      return nil
    }
    // 轻量模式优先用 PiP 窗口尺寸；didTransition 一直给 0 时退化为
    // sourceView 的视频区域尺寸（点），让每帧最多只渲染窗口像素。
    var target = CGSize.zero
    var usedFallback = false
    if pipLiteMode {
      if renderSize.width > 0 && renderSize.height > 0 {
        target = renderSize
      } else {
        target = fallbackRenderSize
        usedFallback = true
      }
    } else if renderSize.width > 0 && renderSize.height > 0 {
      target = renderSize
    }
    var scale = min(1, Self.maxDimension / max(sourceWidth, sourceHeight))
    if target.width > 0 && target.height > 0 {
      // 等比缩放到窗口内（contain）：取两个方向的较小比例，避免为了
      // 铺满一边把另一边也放大，输出像素反而超过窗口尺寸。
      scale = min(
        scale,
        min(target.width / sourceWidth, target.height / sourceHeight)
      )
    }
    let size = CGSize(
      width: (sourceWidth * scale).rounded(),
      height: (sourceHeight * scale).rounded()
    )
    outputWidth = Int(size.width)
    outputHeight = Int(size.height)
    if usedFallback && target.width > 0 && target.height > 0 {
      let signature =
        "\(Int(target.width))x\(Int(target.height))->"
        + "\(outputWidth)x\(outputHeight)"
      if signature != lastFallbackLogSignature {
        lastFallbackLogSignature = signature
        PipTrace.log(
          "fallback-render: target=\(Int(target.width))x\(Int(target.height)) "
            + "src=\(Int(sourceWidth))x\(Int(sourceHeight)) "
            + "out=\(outputWidth)x\(outputHeight) lite=\(pipLiteMode ? 1 : 0)"
        )
      }
    }
    sizeMs = (CFAbsoluteTimeGetCurrent() - started) * 1000

    let poolStarted = CFAbsoluteTimeGetCurrent()
    if pool == nil || poolSize != size {
      pool = nil
      poolSize = size
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey: Int(size.width),
        kCVPixelBufferHeightKey: Int(size.height),
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      let status = CVPixelBufferPoolCreate(
        nil,
        nil,
        attributes as CFDictionary,
        &pool
      )
      if status != kCVReturnSuccess || pool == nil {
        pool = nil
        PipTrace.log(
          "copy: pool create failed status=\(status) "
            + "size=\(Int(size.width))x\(Int(size.height))"
        )
        return nil
      }
    }
    poolMs = (CFAbsoluteTimeGetCurrent() - poolStarted) * 1000
    guard let pool else { return nil }

    stage = "pixelBuffer"
    let pixelBufferStarted = CFAbsoluteTimeGetCurrent()
    var output: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
    guard let output else {
      PipTrace.log(
        "copy: pixel buffer create failed status=\(status) "
          + "size=\(Int(size.width))x\(Int(size.height))"
      )
      return nil
    }
    pixelBufferMs = (CFAbsoluteTimeGetCurrent() - pixelBufferStarted) * 1000

    stage = "render"
    let renderStarted = CFAbsoluteTimeGetCurrent()
    var image = CIImage(cvPixelBuffer: source)
    if scale < 1 {
      image = image.transformed(
        by: CGAffineTransform(
          scaleX: size.width / sourceWidth,
          y: size.height / sourceHeight
        )
      )
    }
    ciContext.render(image, to: output)
    renderMs = (CFAbsoluteTimeGetCurrent() - renderStarted) * 1000
    recordOutputFingerprint(output, verbose: verbose)
    stage = "done"
    return output
  }

  /// Pixel formats `AVSampleBufferDisplayLayer` can show without conversion.
  private static func isDisplayableFormat(_ format: OSType) -> Bool {
    switch format {
    case kCVPixelFormatType_32BGRA,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
      return true
    default:
      return false
    }
  }

  private static func pixelFormatName(_ format: OSType) -> String {
    let bytes = [
      UInt8((format >> 24) & 0xFF),
      UInt8((format >> 16) & 0xFF),
      UInt8((format >> 8) & 0xFF),
      UInt8(format & 0xFF),
    ]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
      return String(bytes: bytes, encoding: .ascii)
        ?? String(format: "0x%08X", format)
    }
    return String(format: "0x%08X", format)
  }

  /// 降采样的目标尺寸。
  ///
  /// 优先用 PiP 小窗的真实渲染尺寸（`didTransitionToRenderSize` 给的），
  /// 它才是「小窗实际需要多少像素」的正确答案。
  ///
  /// 拿不到时（部分机型一直给 0）才退化到 `fallback`（sourceView 的 bounds）。
  /// 但那个 bounds 是播放页上那块视频视图的大小（约 390pt），拿它当目标会
  /// 把 1080p 源判成「超了 1.5 倍」而压到 ~1170px——高配机上这是纯损失清晰度。
  /// 所以高配机在拿不到真实尺寸时干脆不降（返回 .zero，needsDownscale 会放行
  /// 直拷）；只有低内存机才接受 fallback 这个粗略参照。
  private func downscaleTarget(fallback: CGSize) -> CGSize {
    if renderSize.width > 0, renderSize.height > 0 {
      return renderSize
    }
    if Self.isLowMemoryDevice {
      return fallback
    }
    return .zero
  }

  /// 是否低内存设备（6S 那类 ≤2.6GB），与 Dart 侧 ShortVideoPerf.lowMemory 同阈值。
  ///
  /// 一次性算好：`physicalMemory` 是常量，不必每帧问。
  private static let isLowMemoryDevice: Bool = {
    let bytes = ProcessInfo.processInfo.physicalMemory
    return bytes <= UInt64(2_600_000_000)
  }()

  /// 179: 判断轻量模式是否值得先降采样再拷。
  /// 只有「源明显大于目标」时才做——小分辨率源照旧直拷，避免白白缩放。
  private static func needsDownscale(
    width: Int,
    height: Int,
    target: CGSize
  ) -> Bool {
    guard target.width >= 16, target.height >= 16 else { return false }
    let srcMax = max(Double(width), Double(height))
    let dstMax = max(Double(target.width), Double(target.height))
    guard dstMax > 0 else { return false }
    // 源比目标大 1.5 倍以上才值得缩放（否则直拷更省）。
    return srcMax > dstMax * 1.5
  }

  /// 179: 把 BGRA 源帧缩放到小窗尺寸再交给显示层。
  ///
  /// 关键收益：拷贝量从 1920x1080x4(~8MB) 降到窗口像素(通常 <1MB)，
  /// 6S 上单帧从 100~414ms 降到几毫秒。用 vImage 走 Accelerate，
  /// 不落 CoreImage，避免每帧建 CIContext。失败返回 nil，由调用方回退原路径。
  private func downscaleCopy(
    _ source: CVPixelBuffer,
    target: CGSize,
    stage: inout String
  ) -> CVPixelBuffer? {
    let started = CFAbsoluteTimeGetCurrent()
    let srcW = CVPixelBufferGetWidth(source)
    let srcH = CVPixelBufferGetHeight(source)
    guard srcW > 0, srcH > 0 else { return nil }
    guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess
    else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
    guard let srcBase = CVPixelBufferGetBaseAddress(source) else { return nil }
    let srcStride = CVPixelBufferGetBytesPerRow(source)

    let scale = min(
      1.0,
      min(Double(target.width) / Double(srcW), Double(target.height) / Double(srcH))
    )
    let dstW = max(1, Int((Double(srcW) * scale).rounded()))
    let dstH = max(1, Int((Double(srcH) * scale).rounded()))
    let dstSize = CGSize(width: CGFloat(dstW), height: CGFloat(dstH))

    stage = "lite-pool"
    if directPool == nil || directPoolSize != dstSize
      || directPoolFormat != kCVPixelFormatType_32BGRA
    {
      directPool = nil
      directPoolSize = dstSize
      directPoolFormat = kCVPixelFormatType_32BGRA
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey: dstW,
        kCVPixelBufferHeightKey: dstH,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      let status = CVPixelBufferPoolCreate(
        nil, nil, attributes as CFDictionary, &directPool
      )
      if status != kCVReturnSuccess || directPool == nil {
        directPool = nil
        return nil
      }
    }
    guard let pool = directPool else { return nil }
    stage = "lite-copy"
    var output: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
      let out = output
    else { return nil }
    guard CVPixelBufferLockBaseAddress(out, []) == kCVReturnSuccess else {
      return nil
    }
    defer { CVPixelBufferUnlockBaseAddress(out, []) }
    guard let dstBase = CVPixelBufferGetBaseAddress(out) else { return nil }
    let dstStride = CVPixelBufferGetBytesPerRow(out)

    var srcBuf = vImage_Buffer(
      data: srcBase, height: vImagePixelCount(srcH),
      width: vImagePixelCount(srcW), rowBytes: srcStride
    )
    var dstBuf = vImage_Buffer(
      data: dstBase, height: vImagePixelCount(dstH),
      width: vImagePixelCount(dstW), rowBytes: dstStride
    )
    let err = vImageScale_ARGB8888(
      &srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags)
    )
    let totalMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
    if err != kvImageNoError {
      PipTrace.log("lite-copy: vImageScale failed err=\(err)")
      return nil
    }
    if totalMs > 30 {
      PipTrace.log(
        "copy-slow: stage=lite-downscale ms=\(totalMs) src=\(srcW)x\(srcH) "
          + "out=\(dstW)x\(dstH) lite=1"
      )
    }
    recordOutputFingerprint(out, verbose: false)
    stage = "done"
    return out
  }

  /// Copies the source frame into a pooled buffer of the same pixel format,
  /// so the display layer can scale it via `videoGravity` without a CoreImage
  /// render. The copy keeps mpv's recycled source buffer from changing under
  /// the layer after enqueue.
  private func copyDirect(
    _ source: CVPixelBuffer,
    stage: inout String,
    verbose: Bool
  ) -> CVPixelBuffer? {
    let started = CFAbsoluteTimeGetCurrent()
    let format = CVPixelBufferGetPixelFormatType(source)
    let width = CVPixelBufferGetWidth(source)
    let height = CVPixelBufferGetHeight(source)
    let size = CGSize(width: CGFloat(width), height: CGFloat(height))
    let formatName = Self.pixelFormatName(format)

    stage = "direct-pool"
    if directPool == nil || directPoolSize != size || directPoolFormat != format {
      directPool = nil
      directPoolSize = size
      directPoolFormat = format
      let attributes: [CFString: Any] = [
        kCVPixelBufferPixelFormatTypeKey: format,
        kCVPixelBufferWidthKey: width,
        kCVPixelBufferHeightKey: height,
        kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        kCVPixelBufferMetalCompatibilityKey: true,
      ]
      let status = CVPixelBufferPoolCreate(
        nil,
        nil,
        attributes as CFDictionary,
        &directPool
      )
      if status != kCVReturnSuccess || directPool == nil {
        directPool = nil
        PipTrace.log(
          "direct-copy: pool create failed status=\(status) pixfmt=\(formatName)"
        )
        return nil
      }
    }
    guard let pool = directPool else { return nil }

    stage = "direct-copy"
    var output: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output)
    guard let output else {
      PipTrace.log(
        "direct-copy: pixel buffer create failed status=\(status) "
          + "pixfmt=\(formatName)"
      )
      return nil
    }
    guard copyContents(from: source, to: output) else {
      PipTrace.log("direct-copy: content copy failed pixfmt=\(formatName)")
      return nil
    }
    let totalMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
    let details =
      "pixfmt=\(formatName) src=\(width)x\(height) "
      + "directMs=\(totalMs) lite=\(pipLiteMode ? 1 : 0)"
    if verbose {
      PipTrace.log("copy-timing: direct \(details)")
    }
    if totalMs > 30 {
      PipTrace.log("copy-slow: stage=direct-copy ms=\(totalMs) \(details)")
    }
    recordOutputFingerprint(output, verbose: verbose)
    stage = "done"
    return output
  }

  /// Row copy between buffers of the same format and dimensions. No colour
  /// conversion, no scaling.
  private func copyContents(
    from source: CVPixelBuffer,
    to destination: CVPixelBuffer
  ) -> Bool {
    guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
      return false
    }
    defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
    guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else {
      return false
    }
    defer { CVPixelBufferUnlockBaseAddress(destination, []) }
    let planar = CVPixelBufferIsPlanar(source)
    guard planar == CVPixelBufferIsPlanar(destination) else { return false }
    if planar {
      let planeCount = CVPixelBufferGetPlaneCount(source)
      guard planeCount == CVPixelBufferGetPlaneCount(destination) else {
        return false
      }
      for plane in 0..<planeCount {
        guard
          let src = CVPixelBufferGetBaseAddressOfPlane(source, plane),
          let dst = CVPixelBufferGetBaseAddressOfPlane(destination, plane)
        else { return false }
        let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
        let dstStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
        let rows = min(
          CVPixelBufferGetHeightOfPlane(source, plane),
          CVPixelBufferGetHeightOfPlane(destination, plane)
        )
        let rowBytes = min(srcStride, dstStride)
        if srcStride == dstStride {
          memcpy(dst, src, rowBytes * rows)
        } else {
          for row in 0..<rows {
            memcpy(
              dst.advanced(by: row * dstStride),
              src.advanced(by: row * srcStride),
              rowBytes
            )
          }
        }
      }
    } else {
      guard
        let src = CVPixelBufferGetBaseAddress(source),
        let dst = CVPixelBufferGetBaseAddress(destination)
      else { return false }
      let srcStride = CVPixelBufferGetBytesPerRow(source)
      let dstStride = CVPixelBufferGetBytesPerRow(destination)
      let rows = min(
        CVPixelBufferGetHeight(source),
        CVPixelBufferGetHeight(destination)
      )
      let rowBytes = min(srcStride, dstStride)
      if srcStride == dstStride {
        memcpy(dst, src, rowBytes * rows)
      } else {
        for row in 0..<rows {
          memcpy(
            dst.advanced(by: row * dstStride),
            src.advanced(by: row * srcStride),
            rowBytes
          )
        }
      }
    }
    return true
  }

  /// 32 位 FNV-1a。固定步长取样，最多 512 个点；大缓冲时按总字节数
  /// 放大步长，保证覆盖整帧，而不是只读开头那一段。
  private func pixelFingerprint(_ buffer: CVPixelBuffer) -> UInt32? {
    let lockStatus = CVPixelBufferLockBaseAddress(buffer, .readOnly)
    guard lockStatus == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    // 源帧通常是 NV12 平面格式；只在 plane 0（亮度）里取样，避免跨平面
    // 读到不连续的内存。BGRA 输出则是单块数据，按 dataSize 取样。
    let base: UnsafeMutableRawPointer?
    let limit: Int
    if CVPixelBufferIsPlanar(buffer) {
      base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
      limit = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        * CVPixelBufferGetHeightOfPlane(buffer, 0)
    } else {
      base = CVPixelBufferGetBaseAddress(buffer)
      limit = CVPixelBufferGetDataSize(buffer)
    }
    guard let base, limit > 0 else { return nil }
    let stride = max(4096, limit / 512)
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    var hash: UInt32 = 2166136261
    var offset = 0
    var samples = 0
    while offset < limit && samples < 512 {
      hash = (hash ^ UInt32(bytes[offset])) &* 16777619
      samples += 1
      offset += stride
    }
    return hash
  }

  /// 同帧判定的时间戳半边：像素指纹相同且 PTS 仍落在连续播放窗口内。
  /// 返回 PTS 间隔（秒）；nil 表示不是同帧（像素不同 / 时间戳无效 /
  /// 倒退或跳变超过窗口）。只在 frameQueue 上调用。
  private func sameFrameDelta(hash: UInt32, pts: CMTime) -> Double? {
    guard hasLastEnqueuedSourceHash, hash == lastEnqueuedSourceHash else {
      return nil
    }
    guard pts.isValid, lastEnqueuedPts.isValid else { return nil }
    let delta = CMTimeSubtract(pts, lastEnqueuedPts).seconds
    guard delta.isFinite, delta >= 0, delta <= Self.sameFrameMaxPtsGap else {
      return nil
    }
    return delta
  }

  /// seek/换源/flush 后必须清掉同帧基线，否则下一帧即使像素相同也会被吞。
  /// Must run on frameQueue.
  private func resetSameFrameBaseline() {
    hasLastEnqueuedSourceHash = false
    lastEnqueuedSourceHash = 0
    lastEnqueuedPts = .invalid
    sameFrameRun = 0
  }

  /// 只对「内容发生变化、真正要入队」的帧统计连续相同长度；被同帧去重
  /// 跳过的帧不参与，否则 identicalRuns 会继续累加。达到 5/20/60 时各写
  /// 一条 stale-source；达到 5 且 PiP 活跃时先 flush 一次显示层，用来
  /// 区分「显示层缓存」与「源 texture 冻结」。
  private func recordSourceFingerprint(hash: UInt32?, active: Bool) {
    guard let hash else {
      PipTrace.log("fingerprint: source lock failed")
      return
    }
    totalFingerprintFrames += 1
    let same = hasSourceHash && hash == lastSourceHash
    if same {
      identicalRun += 1
    } else {
      identicalRunsSum += identicalRun
      identicalRun = 0
      hasSourceHash = true
      lastSourceHash = hash
    }
    guard same else { return }
    if identicalRun == 5 || identicalRun == 20 || identicalRun == 60 {
      PipTrace.log(
        "stale-source: run=\(identicalRun) "
          + "hash=\(String(format: "%08X", hash)) active=\(active ? "YES" : "NO")"
      )
      if active {
        flushForStale(run: identicalRun)
      }
    }
  }

  /// 对 render 后的 output 算指纹。采样帧写 true/false，直接对应
  /// 「这一帧和上一帧的渲染结果是否不同」；非采样帧只在 changed=false
  /// （疑似卡住）时补一条，保证异常证据不丢。
  private func recordOutputFingerprint(
    _ output: CVPixelBuffer,
    verbose: Bool
  ) {
    guard let hash = pixelFingerprint(output) else {
      if verbose {
        PipTrace.log("out-hash-changed: false (lock failed)")
      }
      return
    }
    let changed = !hasOutputHash || hash != lastOutputHash
    hasOutputHash = true
    lastOutputHash = hash
    // 采样帧记录 true/false；非采样帧只在状态翻转时补一条。冻结期间每帧
    // 都写 false 会重新制造大量噪声，异常持续性由 stale-source 留证。
    let flipped = lastOutputChanged != changed
    lastOutputChanged = changed
    if verbose || flipped {
      PipTrace.log("out-hash-changed: \(changed)")
    }
  }

  private func flushForStale(run: Int) {
    if #available(iOS 17.0, *) {
      displayLayer.sampleBufferRenderer.flush()
    } else {
      displayLayer.flush()
    }
    resetSameFrameBaseline()
    // The source is frozen, so no replacement sample is coming. Repaint the
    // retained frame right away or the flushed layer would stay blank.
    repaintRetainedFrame(reason: "flush-on-stale")
    DispatchQueue.main.async { [weak self] in
      self?.flushShownCount += 1
    }
    PipTrace.log("flush-on-stale: run=\(run)")
  }

  /// seek 后显示层里还排着旧 PTS 的样本；不 flush 的话新帧会排在旧
  /// 时间线上，表现为一直停在 seek 前那一帧。
  private func flushForSeek() {
    if #available(iOS 17.0, *) {
      displayLayer.sampleBufferRenderer.flush()
    } else {
      displayLayer.flush()
    }
    flushShownCount += 1
    frameQueue.async { [weak self] in
      guard let self else { return }
      self.resetSameFrameBaseline()
      // Keep the window painted while the seek round-trips back to Dart.
      self.repaintRetainedFrame(reason: "flush-on-seek")
    }
    PipTrace.log("pip-seek-flush: asked")
  }

  /// 重置 PiP 用的时基并重新锚定。layer 本身不接 controlTimebase，
  /// 这里只保证 delegate 报告的 position/rate 与真实播放位置一致。
  @discardableResult
  private func resetTimebase(targetMs: Int64, reason: String) -> OSStatus {
    let target = CMTime(value: targetMs, timescale: 1000)
    CMTimebaseSetTime(timebase, time: target)
    let rate = isPlaying && !isBuffering ? speed : 0
    let status = CMTimebaseSetRateAndAnchorTime(
      timebase,
      rate: rate,
      anchorTime: target,
      immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock())
    )
    let current = CMTimebaseGetTime(timebase)
    PipTrace.log(
      "timebase-reset: reason=\(reason) rate=\(rate) target=\(targetMs)ms "
        + "time=\(current.seconds) status=\(status)"
    )
    return status
  }

  /// seek / 恢复播放后主动拉几次最新 texture。不能只等下一次回调：
  /// mpv 已经暂停出帧时，显示层不会自己醒来。
  private func requestFramesAfterReset(generation: Int) {
    let delays: [Double] = [0, 0.05, 0.15, 0.35, 0.7]
    for delay in delays {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self, self.seekGeneration == generation else { return }
        self.frameAvailable(force: true)
      }
    }
  }

  /// 会话结束时汇总：total 是真正入队并参与比对的帧数，identicalRunsSum 是
  /// 其中「与上一张入队帧相同」的帧数（去重生效后应接近 0），distinctApprox
  /// 是不同画面的近似数量。sameFrameSkipped 是被同帧去重直接跳过的总数。
  private func writeVerdictIfNeeded() {
    guard !verdictWritten else { return }
    verdictWritten = true
    let total = totalFingerprintFrames
    let runsSum = identicalRunsSum + identicalRun
    let distinct = max(0, total - runsSum)
    PipTrace.log(
      "verdict-frames: total=\(total) identicalRunsSum=\(runsSum) "
        + "distinctApprox=\(distinct) sameFrameSkipped=\(sameFrameDropTotal) "
        + "sameFrameRun=\(sameFrameRun)"
    )
  }

  private func makeSampleBuffer(
    _ pixelBuffer: CVPixelBuffer,
    pts: CMTime? = nil,
    stage: inout String,
    verbose: Bool
  ) -> CMSampleBuffer? {
    stage = "format"
    let matches =
      formatDescription.map {
        CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixelBuffer)
      } ?? false
    if !matches {
      formatDescription = nil
      let status = CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: nil,
        imageBuffer: pixelBuffer,
        formatDescriptionOut: &formatDescription
      )
      if status != 0 {
        PipTrace.log("makeSampleBuffer: format description failed status=\(status)")
      }
    }
    guard let formatDescription else { return nil }

    stage = "sample"
    let presentationTime = pts ?? CMTimebaseGetTime(timebase)
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: presentationTime,
      decodeTimeStamp: .invalid
    )
    var sampleBuffer: CMSampleBuffer?
    let status = CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil,
      imageBuffer: pixelBuffer,
      formatDescription: formatDescription,
      sampleTiming: &timing,
      sampleBufferOut: &sampleBuffer
    )
    guard let sampleBuffer else {
      PipTrace.log(
        "makeSampleBuffer: sample buffer failed status=\(status) "
          + "pts=\(presentationTime.seconds)"
      )
      return nil
    }
    let now = CMTimebaseGetTime(timebase)
    let deltaMs =
      presentationTime.isValid && now.isValid
      ? CMTimeSubtract(now, presentationTime).seconds * 1000 : Double.nan
    if verbose {
      PipTrace.log(
        "pts: value=\(presentationTime.seconds) timebase=\(now.seconds) deltaMs=\(deltaMs)"
      )
    }

    // Frames are already paced by mpv.
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(
      sampleBuffer,
      createIfNecessary: true
    ), CFArrayGetCount(attachments) > 0 {
      let dict = unsafeBitCast(
        CFArrayGetValueAtIndex(attachments, 0),
        to: CFMutableDictionary.self
      )
      CFDictionarySetValue(
        dict,
        Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
      )
    }
    stage = "done"
    return sampleBuffer
  }

  private func enqueue(
    _ sampleBuffer: CMSampleBuffer,
    stage: inout String,
    verbose: Bool
  ) -> Bool {
    stage = "enqueue"
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    let before = CMTimebaseGetTime(timebase)
    let ptsAgeMs =
      pts.isValid && before.isValid
      ? CMTimeSubtract(before, pts).seconds * 1000 : Double.nan
    let began = CACurrentMediaTime()
    let enqueued: Bool
    var didFlush = false
    if #available(iOS 17.0, *) {
      let renderer = displayLayer.sampleBufferRenderer
      if verbose {
        PipTrace.log(
          "enqueue(before): isReadyForMoreMediaData="
            + "\(renderer.isReadyForMoreMediaData) status=\(renderer.status.rawValue) "
            + "layerStatus=\(displayLayer.status.rawValue) "
            + "requiresFlush=\(renderer.requiresFlushToResumeDecoding) "
            + "pts=\(pts.seconds) ptsAgeMs=\(ptsAgeMs)"
        )
      }
      if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
        renderer.flush()
        didFlush = true
      }
      renderer.enqueue(sampleBuffer)
      enqueued = renderer.status != .failed
      let elapsedMs = Int((CACurrentMediaTime() - began) * 1000)
      if verbose || !enqueued || elapsedMs > 30 {
        PipTrace.log(
          "enqueue(after): isReadyForMoreMediaData="
            + "\(renderer.isReadyForMoreMediaData) status=\(renderer.status.rawValue) "
            + "layerStatus=\(displayLayer.status.rawValue) enqueued=\(enqueued) "
            + "elapsedMs=\(elapsedMs)"
        )
      }
    } else {
      if verbose {
        PipTrace.log(
          "enqueue(before): isReadyForMoreMediaData="
            + "\(displayLayer.isReadyForMoreMediaData) "
            + "status=\(displayLayer.status.rawValue) "
            + "requiresFlush=\(displayLayer.requiresFlushToResumeDecoding) "
            + "pts=\(pts.seconds) ptsAgeMs=\(ptsAgeMs)"
        )
      }
      if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
        displayLayer.flush()
        didFlush = true
      }
      displayLayer.enqueue(sampleBuffer)
      enqueued = displayLayer.status != .failed
      let elapsedMs = Int((CACurrentMediaTime() - began) * 1000)
      if verbose || !enqueued || elapsedMs > 30 {
        PipTrace.log(
          "enqueue(after): isReadyForMoreMediaData="
            + "\(displayLayer.isReadyForMoreMediaData) "
            + "status=\(displayLayer.status.rawValue) enqueued=\(enqueued) "
            + "elapsedMs=\(elapsedMs)"
        )
      }
    }
    if enqueued {
      stage = "done"
    } else if didFlush {
      // The flush dropped every queued sample and the replacement was
      // rejected. Without a repaint the window would stay blank.
      repaintRetainedFrame(reason: "enqueue-after-flush")
    }
    return enqueued
  }

  /// Same as the home gesture. There is no public API for this, `suspend` is
  /// a private method of `UIApplication`.
  private static func moveToBackground() {
    UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
  }

  private static func hostWindow() -> UIWindow? {
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
    return windows.first { $0.rootViewController is FlutterViewController }
      ?? windows.first { $0.isKeyWindow }
  }

  /// 兜底渲染尺寸：sourceView 自己的 bounds 优先，依次退到父视图和宿主
  /// 窗口。must be called on the main thread。
  private static func fallbackRenderSize(for view: UIView) -> CGSize {
    let candidates: [CGSize?] = [
      view.bounds.size,
      view.superview?.bounds.size,
      hostWindow()?.bounds.size,
    ]
    for case let size? in candidates where size.width > 0 && size.height > 0 {
      return size
    }
    return .zero
  }

  /// 宿主窗口总数。configure 后如果 sourceView 没进树，这里通常是 0 或
  /// 只剩一个空窗口，和 superview 描述一起就能区分「没插进去」与「插错层」。
  private static func windowCount() -> Int {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .reduce(0) { $0 + $1.windows.count }
  }
}

@available(iOS 15.0, *)
extension PipSession: AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    isActive = true
    pipStartRequested = false
    throttleDropsAtEnter = throttleDropCount
    sameFrameShownAtEnter = sameFrameShownCount
    stopRequested = false
    restoring = false
    startFrameHealthTimer()
    PipTrace.log(
      "WILL start: isActive=\(isActive) sourceViewInTree=\(sourceView.superview != nil) "
        + "throttleDrops=\(throttleDropCount) throttlePct=\(throttlePct) "
        + "idleMs=\(Int(Self.idleFrameInterval * 1000))"
    )
    frameAvailable(force: true)
    sendEvent("onStateChanged", ["active": true])
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    // DidStart 是「小窗真的显示了」的唯一可靠信号。delegate 顺序理论上
    // WillStart 在前，但自动进入时可能只收到 DidStart，这里再置一次，
    // 保证此后 frameAvailable 不再走 idle 节流。
    isActive = true
    pipStartRequested = false
    startRetryScheduled = false
    startFrameHealthTimer()
    // WillStart 可能在自动进入时被整段跳过，这里再取一次基线，
    // 否则 DidStop 的 throttleDropsDuringPip 会把预热期的丢帧也算进来。
    throttleDropsAtEnter = throttleDropCount
    sameFrameShownAtEnter = sameFrameShownCount
    PipTrace.log(
      "DID start: isActive=\(isActive) layerInTree=\(displayLayer.superlayer != nil) "
        + "hasFrame=\(hasFrame) idleMs=\(Int(Self.idleFrameInterval * 1000))"
    )
    logSurface("pip-did-start", reason: "delegate")
    sendEvent("onStateChanged", ["active": true])
    frameAvailable(force: true)
    if !autoEnter && !backgroundOnStart
      && UIApplication.shared.applicationState == .active
      && !stopRequested
    {
      // The start was requested from Home but landed after returning to the
      // foreground with auto-enter already disarmed (C57). Close it instead of
      // popping a PiP window over the app.
      PipTrace.log("DID start: autoEnter=NO foreground -> stop")
      stopRequested = true
      controller.stopPictureInPicture()
    }
    if backgroundOnStart {
      backgroundOnStart = false
      Self.moveToBackground()
    }
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    isActive = false
    pipStartRequested = false
    backgroundOnStart = false
    stopFrameHealthTimer(emitSnapshot: true)
    PipTrace.log("FAILED to start: \(error.localizedDescription)")
    // 真机 diag 里「Failed to start picture in picture」出现过两次、用户再点一次才成：
    // AVKit 在过渡期/纹理刚换完时会偶发拒绝启动。这里自动补一次，仍失败才报错。
    if !startRetryScheduled, hasFrame, textureId != 0,
      controller.isPictureInPicturePossible
    {
      startRetryScheduled = true
      PipTrace.log("FAILED to start: retry once in 400ms")
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
        guard let self else { return }
        self.startRetryScheduled = false
        guard !self.isActive, self.hasFrame, self.textureId != 0,
          self.controller.isPictureInPicturePossible
        else {
          self.reportStartFailure(error)
          return
        }
        PipTrace.log("retry: startPictureInPicture (2nd attempt)")
        self.pendingStart = false
        self.pipStartRequested = true
        self.controller.startPictureInPicture()
      }
      return
    }
    reportStartFailure(error)
  }

  /// 重试也用不上时的统一失败出口（只报一次，避免 Dart 侧重复弹提示）。
  private func reportStartFailure(_ error: Error) {
    sendEvent("onStateChanged", ["active": false, "error": error.localizedDescription])
    DispatchQueue.main.async { [weak self] in self?.onStop?() }
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    PipTrace.log(
      "restore requested: active=\(isActive) sourceViewInTree=\(sourceView.superview != nil)"
    )
    restoring = true
    completionHandler(true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    let throttledDuringPip = throttleDropCount - throttleDropsAtEnter
    let sameFrameDuringPip = sameFrameShownCount - sameFrameShownAtEnter
    isActive = false
    pipStartRequested = false
    stopFrameHealthTimer(emitSnapshot: true)
    cancelSurfaceHold(reason: "pip-stopped")
    // Neither restored nor stopped by the app: closed from the PiP window.
    let closed = !restoring && !stopRequested
    PipTrace.log(
      "DID stop: isActive=\(isActive) closed=\(closed) restoring=\(restoring) "
        + "stopRequested=\(stopRequested) "
        + "throttleDropsDuringPip=\(throttledDuringPip) "
        + "throttlePct=\(throttlePct) "
        + "sameFrameShownDuringPip=\(sameFrameDuringPip) "
        + "flushShown=\(flushShownCount) stallShown=\(stallShownCount) "
        + "retargetsDuringPip=\(retargetDuringPipCount) "
        + "retargetsDuringVisiblePip=\(retargetDuringVisiblePipCount) "
        + "sourceViewInTree=\(sourceView.superview != nil)"
    )
    stopRequested = false
    restoring = false
    sendEvent("onStateChanged", ["active": false, "closed": closed])
    DispatchQueue.main.async { [weak self] in self?.onStop?() }
  }
}

@available(iOS 15.0, *)
extension PipSession: AVPictureInPictureSampleBufferPlaybackDelegate {
  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    isPlaying = playing
    // An explicit play/pause from the PiP controls overrides any automatic
    // hold pause, so a later hold auto-resume must not undo it.
    holdAutoPaused = false
    let rate = playing && !isBuffering ? speed : 0
    if playing {
      // 从暂停恢复时把时基重新锚到当前播放位置，不能只 SetRate：
      // 暂停期间 Dart 推来的 position 可能已经落后，直接恢复会跳。
      resetTimebase(targetMs: max(0, positionMs), reason: "setplaying")
    } else {
      let status = CMTimebaseSetRate(timebase, rate: 0)
      let current = CMTimebaseGetTime(timebase)
      PipTrace.log(
        "timebase-reset: reason=setplaying-pause rate=0 "
          + "time=\(current.seconds) status=\(status)"
      )
    }
    PipTrace.log(
      "pip-setplaying: playing=\(playing) rate=\(rate) pos=\(positionMs)ms "
        + "buffering=\(isBuffering) speed=\(speed)"
    )
    pictureInPictureController.invalidatePlaybackState()
    sendEvent("setPlaying", playing)
    if playing {
      // Dart 侧恢复 media_kit 后不一定马上有 texture 回调；和 seek 一样
      // 主动拉几次帧，确保 PiP 不停在暂停画面。
      seekGeneration &+= 1
      requestFramesAfterReset(generation: seekGeneration)
    }
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> CMTimeRange {
    if isLive || !(duration.seconds > 0) {
      return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    return CMTimeRange(start: .zero, duration: duration)
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    !isPlaying
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {
    // Reported in points.
    let scale = max(sourceView.traitCollection.displayScale, 1)
    let size = CGSize(
      width: Double(newRenderSize.width) * scale,
      height: Double(newRenderSize.height) * scale
    )
    frameQueue.async { [weak self] in
      guard let self else { return }
      // 轻量模式直接用窗口点数作为渲染像素，强制做一次真正的缩小；
      // 关闭时保持原来的「点数 × displayScale」行为，便于 A/B。
      self.renderSize = self.pipLiteMode
        ? CGSize(
          width: Double(newRenderSize.width),
          height: Double(newRenderSize.height)
        )
        : size
      PipTrace.log(
        "render-size: reported=\(newRenderSize.width)x\(newRenderSize.height) "
          + "used=\(Int(self.renderSize.width))x\(Int(self.renderSize.height)) "
          + "lite=\(self.pipLiteMode ? 1 : 0)"
      )
      DispatchQueue.main.async { self.frameAvailable(force: true) }
    }
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    let deltaSeconds = skipInterval.seconds
    let deltaMs =
      deltaSeconds.isFinite ? Int64((deltaSeconds * 1000).rounded()) : 0
    let currentMs = max(0, positionMs)
    var targetMs = currentMs + deltaMs
    let durationSeconds = duration.seconds
    let durationMs =
      durationSeconds > 0 && durationSeconds.isFinite
      ? Int64((durationSeconds * 1000).rounded()) : 0
    if !isLive && durationMs > 0 {
      targetMs = min(max(0, targetMs), durationMs)
    } else {
      targetMs = max(0, targetMs)
    }
    positionMs = targetMs
    let status = resetTimebase(targetMs: targetMs, reason: "skip")
    flushForSeek()
    seekGeneration &+= 1
    let generation = seekGeneration
    let rate = isPlaying && !isBuffering ? speed : 0
    PipTrace.log(
      "pip-seek: delta=\(deltaMs) target=\(targetMs) current=\(currentMs) "
        + "duration=\(durationMs) rate=\(rate) status=\(status)"
    )
    // 原生不能直接 seek mpv：把目标位置交给 Dart，由 media_kit 真正执行。
    // Dart 侧 seek 完成后会回传 position，帧回调继续供 PiP。
    sendEvent("skip", ["delta": Int(deltaMs), "target": Int(targetMs)])
    requestFramesAfterReset(generation: generation)
    completionHandler()
  }

  func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    false
  }
}

private final class SampleBufferView: UIView {
  override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
}

// MARK: - Texture tracking

/// Hooks the engine's `FlutterTextureRegistry` to keep track of registered
/// textures and to observe their frame updates. Main thread only.
private enum TextureTracker {
  private final class WeakTexture {
    weak var value: FlutterTexture?
    init(_ value: FlutterTexture) { self.value = value }
  }

  private static var textures = [Int64: WeakTexture]()
  private static var installed = false

  static var onFrameAvailable: ((Int64) -> Void)?
  static var onTextureUnregistered: ((Int64) -> Void)?
  /// 新纹理注册回调。播放器重建拿到新 textureId 后靠它把 PiP 源接过去。
  static var onTextureRegistered: ((Int64) -> Void)?

  static func texture(for textureId: Int64) -> FlutterTexture? {
    textures[textureId]?.value
  }

  static func install(on registry: FlutterTextureRegistry) {
    guard !installed, let cls = object_getClass(registry) else { return }
    installed = true

    let registerSelector = NSSelectorFromString("registerTexture:")
    let registerHooked = hook(cls, registerSelector) { original in
      typealias Function = @convention(c) (AnyObject, Selector, AnyObject) -> Int64
      let function = unsafeBitCast(original, to: Function.self)
      let block: @convention(block) (AnyObject, AnyObject) -> Int64 = { this, texture in
        let textureId = function(this, registerSelector, texture)
        if let texture = texture as? FlutterTexture {
          Self.textures = Self.textures.filter { $0.value.value != nil }
          Self.textures[textureId] = WeakTexture(texture)
        }
        // 通知 PiP：重建后的新纹理已注册，可以把源接过去。
        Self.onTextureRegistered?(textureId)
        return textureId
      }
      return unsafeBitCast(block, to: AnyObject.self)
    }

    let frameAvailableSelector = NSSelectorFromString("textureFrameAvailable:")
    let frameHooked = hook(cls, frameAvailableSelector) { original in
      typealias Function = @convention(c) (AnyObject, Selector, Int64) -> Void
      let function = unsafeBitCast(original, to: Function.self)
      let block: @convention(block) (AnyObject, Int64) -> Void = { this, textureId in
        function(this, frameAvailableSelector, textureId)
        Self.onFrameAvailable?(textureId)
      }
      return unsafeBitCast(block, to: AnyObject.self)
    }

    let unregisterSelector = NSSelectorFromString("unregisterTexture:")
    let unregisterHooked = hook(cls, unregisterSelector) { original in
      typealias Function = @convention(c) (AnyObject, Selector, Int64) -> Void
      let function = unsafeBitCast(original, to: Function.self)
      let block: @convention(block) (AnyObject, Int64) -> Void = { this, textureId in
        // Notify before the texture goes away so the PiP layer can hold its
        // last frame instead of losing the surface.
        Self.onTextureUnregistered?(textureId)
        function(this, unregisterSelector, textureId)
        Self.textures[textureId] = nil
      }
      return unsafeBitCast(block, to: AnyObject.self)
    }

    PipTrace.log(
      "pip-surface: hooks register=\(registerHooked ? "OK" : "NO") "
        + "frame=\(frameHooked ? "OK" : "NO") "
        + "unregister=\(unregisterHooked ? "OK" : "NO")"
    )
  }

  @discardableResult
  private static func hook(
    _ cls: AnyClass,
    _ selector: Selector,
    _ makeBlock: (IMP) -> AnyObject
  ) -> Bool {
    guard let method = class_getInstanceMethod(cls, selector) else {
      NSLog("PipPlugin: \(cls) does not respond to \(selector)")
      return false
    }
    let imp = imp_implementationWithBlock(makeBlock(method_getImplementation(method)))
    // Add an override if the method is inherited, so the superclass is untouched.
    if !class_addMethod(cls, selector, imp, method_getTypeEncoding(method)) {
      method_setImplementation(method, imp)
    }
    return true
  }
}

/// 142: 主线程延迟探针。后台串行队列每 500ms dispatch 一次到主队列，测「实际到达」
/// 比「发出」晚了多少；>300ms 记一条 `main-stall`。用来把前台 position gap 对上
/// 「原生主线程到底被堵了多久」，从而区分是原生同步活、GPU 栅格化还是流投递滞后。
/// 只写日志、极小开销、出错静默，不影响播放。
/// 143: 主线程卡顿「点名器」。
///
/// 142 的旧探针只测「主线程晚了多少毫秒」（delay），知道卡了 2 秒却不知道堵在
/// 哪个函数——而 diag 显示堵的瞬间 PipPlugin 一条日志都没有，说明堵在插件之外
/// 的渲染/引擎侧。这里改成：主线程每 100ms 打一次心跳；后台线程一旦发现心跳
/// 停了 >300ms，就**直接采主线程的 PC + 帧指针栈并符号化**，输出
/// `main-stack: <符号> <- <调用者> ...`，一次点名堵在哪个函数。
final class MainThreadStallProbe {
  static let shared = MainThreadStallProbe()
  private let queue = DispatchQueue(label: "com.example.piliplus.mainstall", qos: .userInitiated)
  private var timer: DispatchSourceTimer?
  private var beatTimer: DispatchSourceTimer?
  private let intervalMs = 250
  private let thresholdMs = 300
  private let lock = NSLock()
  private var lastBeat: CFTimeInterval = 0
  private var reportedUntilBeat: CFTimeInterval = 0
  private var mainThreadPort: mach_port_t = 0
  private var started = false

  func start() {
    guard !started else { return }
    started = true
    // 主线程心跳：每 100ms 记一次时间。这段本身极轻（只写一个变量）。
    let b = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    b.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
    b.setEventHandler { [weak self] in
      guard let self else { return }
      if self.mainThreadPort == 0 {
        self.mainThreadPort = pthread_mach_thread_np(pthread_self())
      }
      self.lock.lock(); self.lastBeat = CACurrentMediaTime(); self.lock.unlock()
    }
    b.resume()
    beatTimer = b

    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs),
               leeway: .milliseconds(50))
    t.setEventHandler { [weak self] in self?.check() }
    t.resume()
    timer = t
  }

  private func check() {
    lock.lock()
    let beat = lastBeat
    lock.unlock()
    guard beat > 0 else { return }
    let now = CACurrentMediaTime()
    let stalledMs = Int((now - beat) * 1000)
    guard stalledMs > thresholdMs else { return }
    // 一次卡顿只报一次：同一心跳之后的重复检查跳过，避免刷屏。
    lock.lock()
    let dup = reportedUntilBeat >= beat
    if !dup { reportedUntilBeat = now }
    lock.unlock()
    if dup { return }
    PipTrace.log("main-stall: delayMs=\(stalledMs) phase=\(PipTrace.phase())")
    var samples: [String] = []
    for _ in 0..<6 {
      let s = sampleOnce()
      if !s.isEmpty { samples.append(s) }
      usleep(40_000)
    }
    if !samples.isEmpty {
      PipTrace.log("main-stack: " + samples.joined(separator: " || "))
    }
  }

  /// 采一次主线程栈：从线程状态直接拿 PC 和 LR（返回地址）两帧并符号化。
  /// 只读寄存器、不解引用任何内存，绝对不会崩；PC=正在执行的函数，
  /// LR=它的调用者，两帧足够点名堵在哪个函数。
  private func sampleOnce() -> String {
    guard let regs = mainThreadRegs() else { return "" }
    var frames: [String] = [symbolize(regs.pc)]
    if regs.lr != 0 { frames.append(symbolize(regs.lr)) }
    return frames.joined(separator: " <- ")
  }

  private func mainThreadRegs() -> (pc: UInt, lr: UInt)? {
    let port = mainThreadPort
    guard port != 0 else { return nil }
    #if arch(arm64)
    var state = arm_thread_state64_t()
    var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &state) {
      $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
        thread_get_state(port, ARM_THREAD_STATE64, $0, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return nil }
    return (UInt(state.__pc), UInt(state.__lr))
    #else
    return nil
    #endif
  }

  private func symbolize(_ rawPC: UInt) -> String {
    guard rawPC != 0 else { return "0x0" }
    var info = Dl_info()
    if dladdr(UnsafeRawPointer(bitPattern: rawPC), &info) != 0, let name = info.dli_sname {
      let base: UInt = info.dli_saddr.map { UInt(bitPattern: $0) } ?? 0
      return "\(String(cString: name))+\(rawPC &- base)"
    }
    if let fname = info.dli_fname {
      return "\(String(cString: fname))+0x\(String(rawPC, radix: 16))"
    }
    return "0x\(String(rawPC, radix: 16))"
  }
}
