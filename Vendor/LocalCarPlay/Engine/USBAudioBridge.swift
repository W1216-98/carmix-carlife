import AVFoundation
import Foundation

struct CarPlayPCMDescriptor {
    let id: UUID
    let type: Int
    let audioType: String
}

/// Converts every CarPlay audio stream to build-142's single wired format
/// (48 kHz, 2 channels, Int16 interleaved), mixes them on the host clock and
/// emits 4096-byte packets. The Bluetooth route never constructs this bridge.
final class CarLifeUSBAudioBridge {
    private final class Stream {
        let descriptor: CarPlayPCMDescriptor
        /// 已不再使用 AVAudioConverter：手写线性插值代替，见 resample48Stereo16。
        /// 之前每建一个 Stream 就 new 一个 converter，导航流每个包一个新 id，
        /// 等于每秒 new 几十个 converter，把串行音频队列拖到积压。
        let output: AVAudioFormat
        var ended = false
        var lastAt: Double = 0
        /// 手写重采样用：上一包最后一帧的左右声道，保证包与包之间插值连续，不出爆音。
        var lastLeft: Float = 0
        var lastRight: Float = 0
        /// 导航播报时把音乐压下去用的增益，带 21ms 斜坡，避免爆音。
        var targetGain: Float = 1
        var lastGain: Float = 1
        init(_ descriptor: CarPlayPCMDescriptor, input: AVAudioFormat) throws {
            self.descriptor = descriptor
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                sampleRate: Double(CarLifePCMAccumulator.sampleRate),
                channels: AVAudioChannelCount(CarLifePCMAccumulator.channels),
                interleaved: true) else { throw ProtocolError.malformed("USB PCM format") }
            output = format
            _ = input
        }
    }

    private let queue = DispatchQueue(label: "xingge.usb.pcm", qos: .userInitiated)
    private let lock = NSLock()
    private var epoch: UUID?
    private var pending = 0
    private var streams: [UUID: Stream] = [:]
    private var ended: Set<UUID> = []
    private var mixer = CarLifePCMAccumulator()
    private var startMicros: UInt64?
    /// CarMix 改：PCM 按「累计帧」定位，不按 RTP 时间戳算。
    /// 批量解码后一个 7168 帧的块带的是它末尾的时间戳，换算成帧位置会比上一块末尾还早，
    /// 累加器把整块当“过期”扔掉，听感就是一顿一顿。累计帧永远接在上一块后面，不会重叠也不会丢。
    private var nextFrame: Int64 = 0
    /// CarMix 加的：解出来的 PCM 不再“有多少发多少”，先攒 3 块（约 64ms）再用定时器匀速发，
    /// 否则每个包一到就发一块，Wi-Fi 一抖车机就欠载，听感是一卡一卡。
    private var outQueue: [(Data, Int64)] = []
    private var primed48 = false
    private var clockStart: Double?
    private var emittedFrames: Int64 = 0
    private var timer: DispatchSourceTimer?
    private var debugIn: Int64 = 0
    private var debugOut: Int64 = 0
    private var debugNs: Int64 = 0
    private var debugDrop: Int64 = 0
    /// 导航/提示音（CarPlay type 101）最近一次到达的时刻；在此之前 music 走 duck 增益。
    private var alertUntil: Double = 0
    /// 最近一次收到音乐（102）包的时刻。只有音乐确实停了才允许注入静音块，
    /// 否则正常播放时偶然排空一次队列就插静音，会和后面音乐块的时间戳打架。
    private var lastMediaAt: Double = 0
    /// iOS 通过 duckAudio/unduckAudio 下发的目标增益和到期时间（载波时间）。
    private var duckGain: Float = 1
    private var duckUntil: Double = 0
    private var ducking = false
    /// v2.2.6：duck 日志最小间隔，避免同秒 16 组 on/off 刷屏（行为不变，只压日志）。
    private var lastDuckLogAt: Double = 0
    // v2.0.5r22：duckHoldUntil 删除。用户要求「导航声音一过就不压低音乐」。
    private var loggedStreams: Set<String> = []
    /// 导航/提示音先攒在这里，由 pump 按输出时钟逐块混进去。
    /// 直接改队首块会被 pump 抢在前面发走，语音就断成一段一段——这正是"一卡一卡"的来源。
    private var alertBuf: [Int16] = []
    /// 导航播报在 48k 主时间轴上的写指针。语音包天然连续，靠它把 960 帧一包铺成无缝一条。
    private var alertFrame: Int64?
    /// 语音连续队列第一帧对应的主机帧号，-1 表示队列为空、下次开口要重新预垫。
    /// 语音靠它按「绝对位置」叠进输出块，不再被音乐的 1024 帧网格拖着走。
    private var alertCursor: Int64 = -1
    /// v1.9.1：语音自己的时钟锚点，和音乐的输出时钟完全分开。
    /// 以前语音的预垫和追平都挂在音乐的 emittedFrames/clockStart 上，
    /// 音乐一停、一重起、一被丢块，语音的节奏就跟着被动过。
    /// 现在语音开口时记下「本句起始输出帧 + 起始时刻」，之后按自己的时钟算它该到哪儿。
    private var alertClockStart: Double?
    private var alertBaseFrame: Int64 = 0
    /// v1.9.2：语音开口预垫块数。1.8.7 为了抗抖把它抬到 14 块（≈298ms），
    /// 代价是导航播报比画面晚 0.3 秒、句首听着拖。现在语音有自己的时钟锚点、
    /// 也有静音补块顶着，不再需要这么厚的垫子，回落 2 块（≈43ms），句首跟上画面。
    private static let alertLeadBlocks: Int64 = 20
    /// 桥侧真实欠载计数（按 48k 主机时钟落后两块以上算一次），只用于日志诊断。
    private var underrunEvents = 0
    /// 上一次真正往 CarLife 发出音频块的时刻（v1.9.2 真欠载判定用）。
    private var lastSinkAt: Double = 0
    /// v2.0.0：语音占用期间「原地保留」——音乐不再是压低，而是整段让位：
    /// 只往车机送静音块把 PCM 时钟顶住，一个音乐采样都不发。
    /// 这是照 OpenXPlay 的做法（它语音时 IsPlayingOutput=NO、说完立刻 YES）。
    private var voiceHold = false
    /// v2.3.6（P1-5）：voice_hold 的起点。3 秒软超时靠 lastVoiceAt 续期，一旦
    /// 100 流一直有包进来，软超时永远不触发（本轮 voice_hold 只有 on 没有 off）。
    /// 加一个硬上限兜底：无论 lastVoiceAt 怎么动，超过 12 秒必释放。
    private var voiceHoldStartedAt: TimeInterval = 0
    private var lastVoiceAt: Double = 0
    /// v2.0.3r7：这一轮让位里有没有真的收到过语音采样。
    /// 2026-12-29 01:29:47 日志里 100 流反复 SETUP，麦克风又起不来，
    /// 每 0.5 秒就 voice_hold on/off 抖 6 轮、补 6 次播放键，音乐被反复推。
    private var voiceHeard = false
    /// v2.0.5：100 语音（微信录音/通话）单独一条队列、单独一个游标、单独一套时钟。
    /// 以前 100 和 101 导航共用 alertBuf：导航播报和语音一起来时，
    /// 两个流抢同一个游标，一个顶掉另一个 —— 听感就是「导航一顿一顿、语音断句」。
    private var voiceBuf: [Int16] = []
    private var voiceCursor: Int64 = -1
    private var voiceClockStart: Double?
    private var voiceBaseFrame: Int64 = 0
    private static let alertCap = 48_000 * 2
    /// 语音先攒够 3 块（约 64ms）再开口，把解码和网络的抖动吸收掉；语音停了自动复位。
    private var alertPrimed = false
    private var lastAlertAt: Double = 0
    private var sink: ((CarLifeAudioLane, Data?, UInt32) -> Void)?
    var onLog: ((String) -> Void)?
    /// 录音结束（voice_hold 由开变关）时回调，用来给 iPhone 补一个「播放」键把音乐拉回来。
    var onVoiceEnded: (() -> Void)?
    /// v2.3.10（P0-1 兜底档）：2 秒仍无 102 真实音频时的一次性请求出口。
    var onFallbackPlayRequest: (() -> Void)?
    /// v2.2.6（用户收口单）：102 首个「真实音频包」到达时回调一次。
    /// 自动续播必须以「真的收到声音」为触发点，不能用「102 流已就绪」——
    /// 02:36:32 发播放键时 102 还没建立，白等 13 秒才出声，就是这条判据错了。
    var onFirstMediaAudio: (() -> Void)?
    private var reportedFirstMedia = false
    /// 音乐缓冲目标（毫秒），设置页分无线 / USB 有线两套，切模式时由 ProbeModel 下发。
    /// 换算成“块数”后同时决定起播预垫、时钟余量和积压快发/丢弃阈值：
    /// 调大 = 更抗抖动也更钝，调小 = 更跟手但更容易欠载。
    var bufferTargetMS: Int = 288 {
        didSet { targetBlocks = CarLifeUSBAudioBridge.blocks(forMS: bufferTargetMS) }
    }
    private var targetBlocks = 2

    /// 一块 = 1024 帧 @48k ≈ 21.33ms。默认 48ms 两档，正好等于 1.5.x 后期验证过的手感。
    static func blocks(forMS ms: Int) -> Int {
        // 下限抬到 96ms：48ms 只有 2 块，实测每个输出块都在欠载（q=0、每秒 50 次 audio_underrun）。
        let clamped = max(96, min(400, ms))
        let blockMS = Double(CarLifePCMAccumulator.packetFrames) * 1000 / Double(CarLifePCMAccumulator.sampleRate)
        return max(2, Int((Double(clamped) / blockMS).rounded()))
    }

    func setSink(_ sink: ((CarLifeAudioLane, Data?, UInt32) -> Void)?) {
        queue.async { self.sink = sink }
    }

    func begin(_ id: UUID) {
        lock.lock(); epoch = id; lock.unlock()
        queue.async {
            self.clear()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 0.2, repeating: 0.2, leeway: .milliseconds(30))
            timer.setEventHandler { [weak self] in
                self?.expireIdle()
                // 音乐停着时也靠这口心跳把缓冲里的语音推出去。
                self?.pump()
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        lock.lock(); epoch = nil; lock.unlock()
        queue.async { self.clear() }
    }

    private func clear() {
        if let packet = mixer.finish() { emit([packet]) }
        mixer.reset()
        streams.removeAll(); ended.removeAll(); startMicros = nil; nextFrame = 0; stopTicker()
        timer?.setEventHandler {}
        timer?.cancel(); timer = nil
        if !streams.isEmpty || sink != nil { sink?(.music, nil, 0) }
    }

    func append(_ descriptor: CarPlayPCMDescriptor, _ buffer: AVAudioPCMBuffer,
                timestampMicros: UInt64, epoch: UUID) {
        lock.lock(); guard self.epoch == epoch, pending < 48 else {
            lock.unlock()
            queue.async { self.debugDrop += 1 }
            return
        }
        pending += 1; lock.unlock()
        queue.async {
            defer { self.lock.lock(); self.pending -= 1; self.lock.unlock() }
            self.lock.lock(); let current = self.epoch == epoch; self.lock.unlock()
            guard current, !self.ended.contains(descriptor.id) else { return }
            let tBeg = ProcessInfo.processInfo.systemUptime
            do {
                let stream: Stream
                if let existing = self.streams[descriptor.id] {
                    stream = existing
                } else if let reused = self.streams.values.first(where: { $0.descriptor.type == descriptor.type }) {
                    // 导航播报每个包都带新 id，按 type 复用同一路 Stream：
                    // 不然每秒新建几十个对象，插值状态也一直清零。
                    stream = reused
                } else {
                    stream = try Stream(descriptor, input: buffer.format)
                    self.streams[descriptor.id] = stream
                    // 导航流每个包一个新 id，逐条打会把日志刷爆，只按 type+格式报一次。
                    let tag = "\(descriptor.type)|\(buffer.format.sampleRate)|\(buffer.format.channelCount)"
                    if self.loggedStreams.insert(tag).inserted {
                        self.onLog?("usb_audio_stream type=\(descriptor.type) input=\(buffer.format.sampleRate)/\(buffer.format.channelCount) output=48000/2 format=s16le")
                    }
                }
                // CarPlay 导航播报走独立 type=101（Opus 48k 单声道）流，音乐走 type=102。
                // 两路在 mixer 里采样级相加，导航一开口就和音乐同音量，听起来像抢通道。
                // 这里按「101 有包」把音乐压到 30%，播报结束后 0.8 秒恢复，标准 ducking。
                let nowUp = ProcessInfo.processInfo.systemUptime
                // 101 = 导航播报；100 = 微信语音/通话这类短语音。
                // 100 以前按普通音频走 nextFrame，和音乐抢同一个时间轴（两路都 +frames），
                // 结果队列翻倍、音乐被丢、微信语音反而听不到。100 也按语音处理才正确。
                let isAlert = descriptor.type == 101 || descriptor.type == 100
                    || descriptor.audioType.contains("alert") || descriptor.audioType.contains("speech")
                let isMedia = descriptor.type == 102 || descriptor.audioType.contains("media")
                // 只有 music 包才评估 ducking。之前拿 101 的包也走这段，
                // 于是 on/off 每秒抖几十次，音乐音量跟着抽——这才是上一版音乐"忽大忽小"的原因。
                if isMedia, self.voiceHold {
                    // v2.0.2：按你的要求——录音期间音乐先停，录完自动继续播。
                    // 和 2.0.0 那次的区别：100 的输入格式已经清零，iOS 不会再为了“车机供麦”
                    // 把 102 拆掉（2.0.1 日志 14:24:58 就是被拆了才回不来）。
                    // 所以这里的“停”只是不发采样，102 的流、时钟、解码器全部原地保留，
                    // 语音流一收（voice_hold off）下一包音乐就接上，不用等谁去重建。
                    return
                }
                if isMedia {
                    let ducking = nowUp < self.duckUntil
                    let shouldDuck = ducking || nowUp < self.alertUntil || self.voiceHold
                    let gain: Float = ducking ? self.duckGain : 0.30
                    // v2.0.5r3：「更多声音与车机 → 分类音量 → 音乐」真的参与混音，
                    // 不是只存一个数。100% 是原样，50% 就是一半。
                    let userMusic = Self.userVolume("carmix.volume.music")
                    // v2.0.5r22（用户 2026-12-30 01:11 明确要求）：
                    // 「导航声音一过就不压低音乐声音了」，所以删掉 1 秒最短保持。
                    // 抖动靠 alertUntil 的短续期解决，不再额外压一整秒。
                    let effectiveDuck = shouldDuck
                    stream.targetGain = (effectiveDuck ? gain : 1.0) * userMusic
                    if effectiveDuck != self.ducking {
                        self.ducking = effectiveDuck
                        // v2.2.6（user 收口单 P0-2）：02:39:02 同秒 audio_duck on/off 16 组（32 条），
                        // 是「每 20ms 一包都按当前状态打一行」造成的日志风暴。
                        // 现在每个 pacote 只更新状态位，日志按 200ms 最小间隔 + 同目标去重。
                        let nowLog = ProcessInfo.processInfo.systemUptime
                        if nowLog - self.lastDuckLogAt >= 0.2 {
                            self.lastDuckLogAt = nowLog
                            if effectiveDuck {
                                self.onLog?(String(format: "audio_duck on gain=%.2f（语音/导航占用，音乐压低不断流）", gain))
                            } else {
                                self.onLog?("audio_duck off gain=1.00（音乐抬回原音量）")
                            }
                        }
                    }
                }
                guard let data = self.resample48Stereo16(buffer, through: stream) else { return }
                if isAlert {
                    // v1.9.1：压低音乐的续期必须放在「静音包过滤」之前。
                    // 一句导航里有换气停顿，停顿处解出来的是 DTX 空帧，会被下面这行过滤掉；
                    // 以前过滤在前，停顿超过 0.8 秒音乐就自己抬起来、下一句再压下去，
                    // 听感就是「音乐在导航里忽大忽小」。现在先续期，再决定要不要入队。
                    // 句内换气停顿也要继续压着，所以留一个短续期；
                    // 真正「说完就恢复」交给语音流关闭那一刻（见 endOnQueue），不再靠长计时兜。
                    // v2.0.5r22：尾巴从 1.2 秒收到 0.3 秒。播报包本身每 20ms 一包会不断续期，
                    // 所以句内不会抬起；真正说完 0.3 秒内就恢复音乐（用户嫌压太久）。
                    self.alertUntil = nowUp + 0.3
                    if descriptor.type == 100 {
                        // v2.0.5r2（2026-12-29 02:37 日志）：微信一次语音 iOS 会连发十几条
                        // 100 SETUP，每条都只有 DTX 空帧。以前每条都进让位，于是 1 秒里
                        // voice_hold on/off 抖 15 轮，音乐整段被掐、发完也接不回来。
                        // 现在只有「真的解出声音」才进让位；空帧只续期，不动音乐。
                        let voiced = Self.peak(data) > 260
                        if voiced, !self.voiceHold {
                            self.voiceHold = true
                            self.voiceHeard = false
                            self.voiceHoldStartedAt = nowUp
                            // v2.3.6：on 锚在首个真实语音包（此刻），不是 SETUP 100 那一刻 ——
                            // 03:24:56 的 32 字节包是握手包，不是人声。
                            self.onLog?("voice_hold on 录音开始：音乐先停，录完自动继续播（102 流保留不重建）sinceFirstPacketMs=\(Int(nowUp * 1000) % 100000)")
                        }
                        // v2.0.3r6（2026-12-29 日志定位）：只有「真的有声音的 100 包」才算还在说话。
                        // 上一版在这里无条件 lastVoiceAt = now，而微信录完之后 100 流会一直开着、
                        // 每秒送 50 个 3 字节 DTX 空帧，于是 voice_hold 永远不超时、音乐永远回不来
                        // （01:06:23 之后 102 一条解码都没有）。
                        if voiced { self.lastVoiceAt = nowUp; self.voiceHeard = true }
                    }
                    // 静音包不占时间轴：101 建流时 iOS 会连发一串 3 字节 Opus DTX 空帧
                    // （日志里 110 个），102 那边还有 6 字节 AAC 占位包，解出来峰值都是 0。
                    guard Self.peak(data) > 260 else { return }
                    let frames48 = Int64(data.count / (CarLifePCMAccumulator.channels * 2))
                    guard frames48 > 0 else { return }
                    // 语音不再写进音乐 mixer，也不再被 nextFrame 拖着走。
                    // 以前是 at = max(nextFrame, min(af, nextFrame + 1024))：
                    // 音乐每包 1024 帧、语音每包 960 帧，语音每包被顶掉 64 帧，
                    // 包与包之间固定留 1.33ms 空洞，每秒约 47 次 → 一个字被切成三截。
                    // 现在语音进自己的连续队列，出块时按「绝对帧位置」逐采样叠加，
                    // 起点不需要对齐 1024 的块边界，铺出来是一条无缝的线。
                    let voiceLane = descriptor.type == 100
                    if voiceLane {
                        // v2.0.5：100 走自己的队列，和 101 导航彻底分开。
                        if self.voiceCursor < 0 {
                            self.voiceBaseFrame = self.emittedFrames
                            self.voiceClockStart = nowUp
                            self.voiceCursor = self.emittedFrames + Int64(CarLifePCMAccumulator.packetFrames) * Self.alertLeadBlocks
                        }
                        data.withUnsafeBytes { raw in
                            self.voiceBuf.append(contentsOf: raw.bindMemory(to: Int16.self))
                        }
                    } else {
                    if self.alertCursor < 0 {
                        // 开口前预垫（默认 14 块 ≈ 298ms），先把解码和网络抖动吃掉，不让第一块就欠着放。
                        // v1.9.1：同时起一条语音自己的时钟，之后它按自己走，不再看音乐的脸色。
                        self.alertBaseFrame = self.emittedFrames
                        self.alertClockStart = nowUp
                        self.alertCursor = self.emittedFrames + Int64(CarLifePCMAccumulator.packetFrames) * Self.alertLeadBlocks
                    }
                    data.withUnsafeBytes { raw in
                        let p = raw.bindMemory(to: Int16.self)
                        self.alertBuf.append(contentsOf: p)
                    }
                    }
                    self.pump()
                    self.debugNs += Int64((ProcessInfo.processInfo.systemUptime - tBeg) * 1_000_000)
                    return
                }
                if self.startMicros == nil { self.startMicros = timestampMicros }
                let frames48 = data.count / (CarLifePCMAccumulator.channels * 2)
                self.debugIn += Int64(buffer.frameLength); self.debugOut += Int64(frames48)
                if self.debugIn >= 1024 * 100 {
                    self.onLog?("usb_pcm_frames in=\(self.debugIn) out=\(self.debugOut) sent=\(self.emittedFrames) q=\(self.outQueue.count) rs_us=\(self.debugNs) drop=\(self.debugDrop)")
                    self.debugNs = 0; self.debugDrop = 0
                    self.debugIn = 0; self.debugOut = 0
                }
                self.mixer.add(data, atFrame: self.nextFrame, boost: descriptor.type == 100)
                // v2.2.6：102 首个真实音频包。自动续播、gapFromSetup 验收都以这一刻为准。
                if !self.reportedFirstMedia {
                    self.reportedFirstMedia = true
                    self.onLog?("first_media_audio 102 首个真实音频包到达（自动续播以此为准，不看流就绪）")
                    self.onFirstMediaAudio?()
                }
                self.lastMediaAt = ProcessInfo.processInfo.systemUptime
                self.nextFrame += Int64(frames48)
                stream.lastAt = ProcessInfo.processInfo.systemUptime
                self.outQueue.append(contentsOf: self.mixer.drain())
                // 积压太多说明下游跟不上，丢掉旧的保住实时性。缓冲越大，允许的积压也越多。
                if self.outQueue.count > self.targetBlocks + 10 {
                    self.outQueue.removeFirst(self.outQueue.count - (self.targetBlocks + 2))
                }
                self.pump()
                self.debugNs += Int64((ProcessInfo.processInfo.systemUptime - tBeg) * 1_000_000)
            } catch {
                self.onLog?("usb_audio_error \(error.localizedDescription)")
                self.endOnQueue(descriptor.id, epoch: epoch)
            }
        }
    }

    /// 44.1k（AAC 解出来的）转 48k 双声道 Int16。
    /// 之前用 AVAudioConverter 一次 convert：它报 inputRanDry 时只吐出半包（约 557/1115 帧），
    /// Logger 实测 43 包/秒只发出 23 块/秒（应 47 块），声音被拉长一倍、越走越不同步、车机欠载卡顿。
    /// 现在改成手写线性插值：每包严格出 round(1024×48000/44100)=1115 帧，跨包用上一包末帧衔接。
    /// 语音只入缓冲，不碰 outQueue、不占时间轴；怎么混进块由 pump 决定。
    /// iOS 的 duckAudio / unduckAudio 落地。
    /// milliseconds 为 0 表示一直压着，等 unduckAudio 再抬；gain >= 0.99 视为恢复。
    func applyDuck(gain: Float, milliseconds: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            if gain >= 0.99 {
                self.duckUntil = 0
                self.duckGain = 1
            } else {
                self.duckGain = gain
                // iOS 每 500ms 会重发一次 duckAudio。以前按它给的 durationMs 到点就恢复，
                // 于是半秒抬一次、音乐忽大忽小（日志里 10 秒翻了 6 次）。
                // 现在一直压着，只在 unduckAudio 时才抬；6 秒兜底防止它不发 unduck 把音乐压死。
                let hold = max(6.0, Double(milliseconds) / 1000)
                self.duckUntil = ProcessInfo.processInfo.systemUptime + hold
            }
        }
    }

    /// 把语音队列里落在这一块（frame ..< frame+1024）的采样按绝对位置叠上去。
    /// 语音起点可以是任意帧号，跨块自动拆分，所以 960 帧一包也能铺成连续的线。
    private func mixAlert(into block: Data, atFrame frame: Int64) -> Data {
        guard alertCursor >= 0, !alertBuf.isEmpty else { return block }
        let ch = CarLifePCMAccumulator.channels
        let blockFrames = Int64(CarLifePCMAccumulator.packetFrames)
        let blockEnd = frame + blockFrames
        let queued = Int64(alertBuf.count / ch)
        // 语音还整段排在这块后面：这一块不动它。
        if alertCursor >= blockEnd { return block }
        if alertCursor + queued <= frame {
            // v2.0.5r25（用户 2026-12-30：导航还是有一两个字卡顿）：这里原来不管落后多少，
            // 只要整段落在已播位置就 alertBuf.removeAll —— 语音包晚到 20~40ms 就整段被扔掉，
            // 听感正是「一句话中间缺一两个字」。改成：落后不多（≤ 0.35 秒）就只把过期的
            // 一小段丢掉、游标追到当前帧继续播；只有真落后一大截才整段重来。
            let behindFrames = frame - alertCursor
            let tolerance = Int64(Double(CarLifePCMAccumulator.sampleRate) * 0.35)
            if behindFrames > 0 && behindFrames <= tolerance {
                let dropFrames = min(queued, behindFrames)
                alertBuf.removeFirst(Int(dropFrames) * ch)
                alertCursor += dropFrames
                if alertBuf.isEmpty {
                    alertBuf.removeAll(keepingCapacity: true)
                    alertCursor = -1
                    alertClockStart = nil
                }
                onLog?("audio_alert_catchup 落后 \(behindFrames) 帧，丢掉 \(dropFrames) 帧继续播（不整句丢）")
                return block
            }
            alertBuf.removeAll(keepingCapacity: true)
            alertCursor = -1
            alertClockStart = nil
            return block
        }
        var out = block.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard out.count >= Int(blockFrames) * ch else { return block }
        let from = max(frame, alertCursor)
        let to = min(blockEnd, alertCursor + queued)
        guard to > from else { return block }
        let srcStart = Int((from - alertCursor) * Int64(ch))
        let dstStart = Int((from - frame) * Int64(ch))
        let count = Int((to - from) * Int64(ch))
        let g = Self.userVolume("carmix.volume.nav")
        // v2.2.6（用户收口单：101 导航音峰值 1.204 削波）：先把音乐块与语音按浮点相加求峰值，
        // 超过 0.98 就整段整体缩放，不再一采样一采样地硬 clamp —— 硬 clamp 削平波峰会出破音，
        // 用户听到的就是「导航一响就有杂音」。
        var mixed = [Float](repeating: 0, count: count)
        var peak: Float = 0
        for i in 0..<count {
            let v = Float(out[dstStart + i]) + Float(alertBuf[srcStart + i]) * g
            mixed[i] = v
            let magnitude = abs(v)
            if magnitude > peak { peak = magnitude }
        }
        let limit: Float = 32768 * 0.98
        let scale: Float = peak > limit ? limit / peak : 1
        for i in 0..<count {
            out[dstStart + i] = Int16(max(-32768, min(32767, mixed[i] * scale)))
        }
        // 已经播出（或已经过期）的部分丢掉。
        let consumed = Int((to - alertCursor) * Int64(ch))
        if consumed > 0 { alertBuf.removeFirst(consumed); alertCursor = to }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// v2.0.5：100 语音的独立混音，逻辑与导航那条一致，但队列/游标/时钟完全分开。
    private func mixVoice(into block: Data, atFrame frame: Int64) -> Data {
        guard voiceCursor >= 0, !voiceBuf.isEmpty else { return block }
        let ch = CarLifePCMAccumulator.channels
        let blockFrames = Int64(CarLifePCMAccumulator.packetFrames)
        let blockEnd = frame + blockFrames
        let queued = Int64(voiceBuf.count / ch)
        if voiceCursor >= blockEnd { return block }
        if voiceCursor + queued <= frame {
            voiceBuf.removeAll(keepingCapacity: true)
            voiceCursor = -1
            voiceClockStart = nil
            return block
        }
        var out = block.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard out.count >= Int(blockFrames) * ch else { return block }
        let from = max(frame, voiceCursor)
        let to = min(blockEnd, voiceCursor + queued)
        guard to > from else { return block }
        let srcStart = Int((from - voiceCursor) * Int64(ch))
        let dstStart = Int((from - frame) * Int64(ch))
        let count = Int((to - from) * Int64(ch))
        let g = Self.userVolume("carmix.volume.nav")
        for i in 0..<count {
            let v = Int(out[dstStart + i]) + Int(Float(voiceBuf[srcStart + i]) * g)
            out[dstStart + i] = Int16(max(-32768, min(32767, v)))
        }
        let consumed = Int((to - voiceCursor) * Int64(ch))
        if consumed > 0 { voiceBuf.removeFirst(consumed); voiceCursor = to }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// v2.0.5r3：分类音量读的是「更多声音与车机」里那几根滑杆，默认 100%。
    static func userVolume(_ key: String) -> Float {
        let raw = UserDefaults.standard.object(forKey: key) as? Double ?? 100
        return Float(max(0, min(100, raw)) / 100)
    }

    private static func peak(_ data: Data) -> Int {
        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            var m = 0
            for v in p { let a = abs(Int(v)); if a > m { m = a } }
            return m
        }
    }

    /// 一块全零 PCM。音乐停着、语音还在预垫期时用它把输出时钟推过去，
    /// 这样语音的绝对帧游标不用动，预垫也不会被吃掉。
    private static func silenceBlock() -> Data {
        Data(count: CarLifePCMAccumulator.packetFrames * CarLifePCMAccumulator.channels * 2)
    }

    private func resample48Stereo16(_ buffer: AVAudioPCMBuffer, through stream: Stream) -> Data? {
        let inFrames = Int(buffer.frameLength)
        guard inFrames > 0 else { return nil }
        let fmt = buffer.format
        let inCh = Int(fmt.channelCount)
        let inRate = fmt.sampleRate
        guard inRate > 0, inCh > 0 else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        // work[0] 是上一包的最后一帧，本包第 f 帧落在 (f+1)。
        var work = [Float](repeating: 0, count: (inFrames + 1) * 2)
        work[0] = stream.lastLeft
        work[1] = stream.lastRight
        var wrote = false
        if fmt.commonFormat == .pcmFormatFloat32 {
            if fmt.isInterleaved, let raw = list[0].mData {
                let p = raw.assumingMemoryBound(to: Float.self)
                for f in 0..<inFrames {
                    for c in 0..<inCh {
                        let v = p[f * inCh + c]
                        work[(f + 1) * 2 + min(c, 1)] += v
                    }
                }
                wrote = true
            } else {
                for c in 0..<min(inCh, list.count) {
                    guard let raw = list[c].mData else { continue }
                    let p = raw.assumingMemoryBound(to: Float.self)
                    for f in 0..<inFrames { work[(f + 1) * 2 + min(c, 1)] += p[f] }
                }
                wrote = true
            }
        } else if fmt.commonFormat == .pcmFormatInt16 {
            for c in 0..<(fmt.isInterleaved ? 1 : min(inCh, list.count)) {
                guard let raw = list[c].mData else { continue }
                let p = raw.assumingMemoryBound(to: Int16.self)
                for f in 0..<inFrames {
                    let channel = fmt.isInterleaved ? 0 : c
                    if fmt.isInterleaved {
                        for cc in 0..<inCh {
                            work[(f + 1) * 2 + min(cc, 1)] += Float(p[f * inCh + cc]) / 32768
                        }
                    } else {
                        work[(f + 1) * 2 + min(channel, 1)] += Float(p[f]) / 32768
                    }
                }
            }
            wrote = true
        }
        guard wrote else { return nil }
        if inCh == 1 {
            // 导航播报是单声道，不补齐就只从左喇叭出，右声道静音。
            for f in 0...inFrames { work[f * 2 + 1] = work[f * 2] }
        }
        stream.lastLeft = work[inFrames * 2]
        stream.lastRight = work[inFrames * 2 + 1]
        let ratio = inRate / Double(CarLifePCMAccumulator.sampleRate)
        let outFrames = max(1, Int((Double(inFrames) / ratio).rounded()))
        // 之前逐字节 append（每包 2230 次），47 包/秒下把处理线程拖死，
        // pending 上限一超就开始丢包 —— 实测只剩 17 包/秒进桥，声音又卡又拖。改成一次成型。
        var pcm = [Int16](repeating: 0, count: outFrames * 2)
        let gFrom = stream.lastGain
        let gTo = stream.targetGain
        // v1.9.1：音乐压低/恢复改成约 300ms 的平滑斜坡。
        // 以前是把整包（约 23ms）从 1.0 直接滑到 0.3，一压一抬都能听出"抽一下"。
        // 现在每包只走完差值的一小步，十几包到位，听感是连绵下去的。
        let slewFrames = Float(0.30 * Double(CarLifePCMAccumulator.sampleRate))
        let stepFrac = min(1, Float(outFrames) / max(1, slewFrames))
        let gReach = gFrom + (gTo - gFrom) * stepFrac
        let gStep = (gReach - gFrom) / Float(max(1, outFrames))
        work.withUnsafeBufferPointer { w in
            pcm.withUnsafeMutableBufferPointer { dst in
                var g = gFrom
                for n in 0..<outFrames {
                    let pos = 1.0 + Double(n) * ratio
                    var i = Int(pos)
                    if i > inFrames { i = inFrames }
                    if i < 1 { i = 1 }
                    let frac = Float(pos - Double(i))
                    let j = min(i + 1, inFrames)
                    let a0 = w[i * 2], b0 = w[j * 2]
                    let a1 = w[i * 2 + 1], b1 = w[j * 2 + 1]
                    let v0 = (a0 + (b0 - a0) * frac) * g
                    let v1 = (a1 + (b1 - a1) * frac) * g
                    dst[n * 2] = Int16(max(-32768, min(32767, v0 * 32767)))
                    dst[n * 2 + 1] = Int16(max(-32768, min(32767, v1 * 32767)))
                    g += gStep
                }
            }
        }
        stream.lastGain = gReach
        return pcm.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// 按主机时钟追平：累计播放位置当作“允许发到哪里”，到点就发一块，绝不超发。
    /// 之前用定时器，实测只跑到 24 块/秒（应有 47 块/秒），车机就一直欠载、一卡一卡。
    private func pump() {
        let now = ProcessInfo.processInfo.systemUptime
        if clockStart == nil { clockStart = now; emittedFrames = 0 }
        // 语音播完、缓冲也空了，过 0.6 秒复位，下次开口重新预垫。
        if alertCursor >= 0, alertBuf.isEmpty, now - lastAlertAt > 0.25 {
            alertPrimed = false
            alertCursor = -1
            alertClockStart = nil
            // v2.0.3r4（用户 2026-12-29 拍板）：导航解码流不再逐句释放。
            // 旧日志 14 秒里出现 36 次 usb_alert_stream_released，每句导航都把 101 的
            // 解码器连同插值/增益状态扔掉、下一句再重建再预垫，句首句尾各切一刀，
            // 听感就是「一个字一顿」。101 流本身是常驻的，解码器留着即可。
        }
        // 音乐没在播（或还没起播）时，语音不能干等着，但也绝不能再像以前那样
        // 把语音队首直接抠出来发、还把游标改成「当前位置 + 1 块」——
        // 那等于把 298ms 的预垫砍成 21ms，导航头几个字必然被输出时钟追上、断断续续。
        // v1.9.1：改成发静音块把时钟往前推，语音游标一个字都不动，
        // 到点由 mixAlert 按绝对帧位置叠进来，预垫完整保留。
        // v2.0.3r4：整段导航说完、缓冲空了、且过了 1.2 秒，才把音乐抬回原音量。
        // 以前是 101 流一结束就立刻 unduck，句尾会突然一冲，听起来忽大忽小。
        // v2.0.5r25：用户明确要求「导航声音一过就不压低音乐」。
        // 以前要等 alertCursor 复位（空档 0.6 秒）才抬回，听感是导航说完音乐还闷着半秒多。
        // 现在只要这一句的缓冲读空、且过了 alertUntil 的 0.3 秒尾巴，就立刻抬回。
        if ducking, !voiceHold, now > alertUntil, alertBuf.isEmpty {
            ducking = false
            alertCursor = -1
            alertPrimed = false
            alertClockStart = nil
            onLog?("audio_duck off gain=1.00（导航声音一过立刻抬回音乐）")
        }
        if voiceHold {
            // v2.3.10（用户点名）：一条微信语音里只要人还在说，音乐就不许插回来。
            // 2.3.9 的 3 秒判据会把一句 62 秒的语音切成两截 ——
            // xingge 7.log：03:22:49 on → 03:22:56 「3.0 秒无真实声音」off(heldMs=6785)
            // → 03:22:58 又 on → 03:23:03 又 off(heldMs=5518) → 03:23:18 才 carplay_voice_end。
            // 一条语音里音乐被停两次、接回两次，听感就是「卡卡的」。
            // 真正的结束信号是 100 流被 TEARDOWN（见 endOnQueue 的 voice_hold off 录音结束），
            // 这里只留「防 100 流不结束」的兜底：句间停顿放宽到 8 秒，硬上限放到 60 秒
            // （一条微信语音的物理上限），让正常长语音永远走不到硬超时。
            let limit = voiceHeard ? 8.0 : 0.8
            let heldFor = now - voiceHoldStartedAt
            // v2.3.6（P1-5）：释放与打点写在同一处，不许出现「打了 off 点但状态没释放」
            // 或「状态释放了但没打点」。硬超时兜住 lastVoiceAt 被持续续期的情况。
            if now - lastVoiceAt > limit || heldFor > 60.0 {
                let reason = heldFor > 60.0
                    ? "硬超时 \(String(format: "%.0f", heldFor)) 秒强制恢复（60 秒整段语音上限）"
                    : "\(String(format: "%.1f", limit)) 秒无真实声音，音乐接回"
                voiceHold = false
                voiceHeard = false
                voiceHoldStartedAt = 0
                onLog?("voice_hold off \(reason) heldMs=\(Int(heldFor * 1000)) heldReleased=true")
                onVoiceEnded?()
            }
        }
        if outQueue.isEmpty, alertCursor >= 0 || voiceCursor >= 0 || voiceHold, now - lastMediaAt > 0.25 {
            let blockFrames = Int64(CarLifePCMAccumulator.packetFrames)
            if !primed48 {
                // 还没起播：一次把预垫块数铺够，别等定时器一块一块挤。
                let fill = max(2, targetBlocks)
                for i in 0..<fill {
                    outQueue.append((Self.silenceBlock(), Int64(i) * blockFrames))
                }
            } else {
                // 已经起播：按**语音自己的时钟**补到该有的位置，不看音乐的时间轴。
                // 音乐停了、重起了、被丢过块，都不会再影响语音的出块节奏。
                let voiceDue = alertBaseFrame
                    + Int64(max(0, now - (alertClockStart ?? now)) * Double(CarLifePCMAccumulator.sampleRate))
                    + blockFrames * Int64(max(2, targetBlocks))
                let voiceBase = max(alertBaseFrame, emittedFrames)
                var fill = Int((voiceDue - voiceBase) / blockFrames)
                if fill < 1 { fill = 1 }
                if fill > targetBlocks + 4 { fill = targetBlocks + 4 }
                for i in 0..<fill {
                    outQueue.append((Self.silenceBlock(), voiceBase + Int64(i) * blockFrames))
                }
            }
        }
        // 起播先垫 targetBlocks 块（默认 2 块 = 43ms），之后按真实时间放行。
        let blocks = max(2, targetBlocks)
        if !primed48 {
            guard outQueue.count >= blocks else { return }
            primed48 = true
            emittedFrames = 0
            clockStart = now
        }
        var allowed = Int64(max(0, now - (clockStart ?? now)) * Double(CarLifePCMAccumulator.sampleRate))
            + Int64(CarLifePCMAccumulator.packetFrames * blocks)
        // 队列堆到 blocks+4 说明我们已经落后，直接快发回到 blocks+1 块，不然延迟只会越滚越大。
        if outQueue.count > blocks + 4 {
            allowed = max(allowed, emittedFrames + Int64((outQueue.count - (blocks + 1)) * CarLifePCMAccumulator.packetFrames))
        }
        // v1.9.2：队列里始终留一点垫子（最多 4 块 ≈ 85ms），不再一见包就立刻发空。
        // 1.8.8/1.9.1 日志里 q 长期是 0，意思是每来一包立刻原样发出去，车机端一个垫子都没有，
        // Wi-Fi 一抖就断粮 → 落后 110~370ms、导航「拖拖拉拉」。留 4 块以后，
        // 抖动由垫子吃掉，输出时刻稳定，落后不再累积。
        let keep = min(blocks, 4)
        while !outQueue.isEmpty, emittedFrames + Int64(CarLifePCMAccumulator.packetFrames) <= allowed,
              outQueue.count > keep {
            var item = outQueue.removeFirst()
            if alertCursor >= 0 { item.0 = mixAlert(into: item.0, atFrame: item.1) }
            if voiceCursor >= 0 { item.0 = mixVoice(into: item.0, atFrame: item.1) }
            let ms = UInt32(max(0, item.1) * 1000 / Int64(CarLifePCMAccumulator.sampleRate))
            sink?(.music, item.0, ms)
            lastSinkAt = now
            emittedFrames += Int64(CarLifePCMAccumulator.packetFrames)
        }
        // 真实欠载统计。原来「欠载」只在 App 本机播放那条路上加，我们走 CarLife 从不本机播，
        // 所以日志里永远「欠载=0」，等于瞎的。这里按 48k 主机时钟算：应该发到 due，
        // 实际落后两块（43ms）以上，就说明车机端已经断粮，记一次。
        // v1.9.2：欠载统计改成「真的断粮」——不看落后时间，只看距离上一次真正发出去的间隔。
        // 旧算法在 21.33ms 的出块粒度下，只要队列薄一点就必然报 43ms「落后」，
        // 1.8.8 和 1.9.1 都是每秒 50 次，全是噪声，把真问题埋掉了。
        // 现在：已经起播、队列空了、且离上次出块超过 45ms（两块多），才算一次真欠载。
        if primed48, outQueue.isEmpty, lastSinkAt > 0 {
            let gap = now - lastSinkAt
            if gap > 0.045 {
                underrunEvents += 1
                if underrunEvents == 1 || underrunEvents % 50 == 0 {
                    let ms = Int(gap * 1000)
                    onLog?("audio_underrun 真断粮 空档=\(ms)ms 累计=\(underrunEvents)")
                }
            }
        }
    }

    private func stopTicker() {
        primed48 = false
        clockStart = nil
        emittedFrames = 0
        underrunEvents = 0
        outQueue.removeAll(keepingCapacity: true)
        alertBuf.removeAll(keepingCapacity: true)
        alertFrame = nil
        alertCursor = -1
        alertClockStart = nil
        alertBaseFrame = 0
    }

    private func emit(_ packets: [(Data, Int64)]) {
        for (data, frame) in packets {
            let ms = UInt32(max(0, frame) * 1000 / Int64(CarLifePCMAccumulator.sampleRate))
            sink?(.music, data, ms)
        }
    }

    func end(_ id: UUID, epoch: UUID) {
        queue.async { self.endOnQueue(id, epoch: epoch) }
    }

    private func endOnQueue(_ id: UUID, epoch: UUID) {
        lock.lock(); let current = self.epoch == epoch; lock.unlock()
        guard current else { return }
        ended.insert(id)
        guard let removed = streams.removeValue(forKey: id) else { return }
        removed.ended = true
        // v1.9.1：导航/微信语音这条流真的收了 → 立刻把音乐放回来（说完就恢复）。
        // 以前全靠「最后一个包 + 1.5 秒」兜，句与句之间音乐被抬高又压下，听着忽大忽小。
        let endedType = removed.descriptor.type
        let endedAudioType = removed.descriptor.audioType
        let endedAlert = endedType == 101 || endedType == 100
            || endedAudioType.contains("alert") || endedAudioType.contains("speech")
        if endedAlert,
           !streams.values.contains(where: {
               $0.descriptor.type == 101 || $0.descriptor.type == 100
                   || $0.descriptor.audioType.contains("alert") || $0.descriptor.audioType.contains("speech")
           }) {
            if endedType == 100 {
                // 微信语音这条流收了：音乐立刻放回来，用户说完就要能听到。
                alertUntil = 0
                if ducking {
                    ducking = false
                    onLog?("audio_duck off gain=1.00（语音流已收，音乐立刻恢复）")
                }
            }
            // 101 导航不在这里抬起：交给 pump，整段说完满 1.2 秒才恢复，句间保持压低。
        }
        if voiceHold, !streams.values.contains(where: { $0.descriptor.type == 100 }) {
            voiceHold = false
            onLog?("voice_hold off 录音结束，音乐继续播（102 流未重建）")
            onVoiceEnded?()
        }
        // A prompt stream ending must not cut the music stream mid-packet.
        guard streams.isEmpty else { return }
        if let packet = mixer.finish() { emit([packet]) }
        mixer.reset()
        startMicros = nil; nextFrame = 0; stopTicker()
        sink?(.music, nil, 0)
    }

    /// v2.3.10（用户合并稿 P0-1 兜底档）：voice_end 后 2 秒仍没有 102 真实音频时补一次请求。
    /// 「推断成功 ≤1s」走 102 不动这条路；这一条只兜「源侧还是把 102 拆了」的情况，
    /// 让音乐最晚 2 秒回来。是否真的发播放键由上层状态机按 status/real 门控，
    /// 连续无效不占额度（`play_auto_trigger` 已有该项）。
    func voiceEndFallbackIfStillSilent() {
        queue.async { [weak self] in
            guard let self else { return }
            let since = ProcessInfo.processInfo.systemUptime - self.lastMediaAt
            guard since >= 2.0 else {
                self.onLog?("voice_end_fallback_skip sinceMediaMs=\(Int(since * 1000)) 102 已有真实音频，不占播放键额度")
                return
            }
            self.onLog?("voice_end_fallback_trigger sinceMediaMs=\(Int(since * 1000)) voice_end 后 2 秒仍无 102 真实音频，补一次兜底请求")
            self.onFallbackPlayRequest?()
        }
    }

    /// 麦克风静音判定「这句录完了」时由上层调用：马上结束让位、音乐接回。
    func endVoiceHoldNow(reason: String) {
        queue.async { [weak self] in
            guard let self, self.voiceHold else { return }
            self.voiceHold = false
            self.onLog?("voice_hold off \(reason)，音乐立刻接回")
            self.onVoiceEnded?()
        }
    }

    /// v2.0.5r4：录音一结束就走这里 —— 立刻取消降音/让位，把音乐接回来。
    /// 用户要的是「录完用音乐播放键接回去」，所以这里不靠后台音轨，靠播放键 + 取消降音。
    func resumeMusicNow(reason: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let nowUp = ProcessInfo.processInfo.systemUptime
            let wasHeld = self.voiceHold
            self.voiceHold = false
            self.duckUntil = 0
            self.alertUntil = 0
            for stream in self.streams.values { stream.targetGain = Self.userVolume("carmix.volume.music") }
            self.onLog?(wasHeld ? "录音结束，音乐已接回（\(reason)）" : "录音结束，音乐本来没被掐，保持播放（\(reason)）")
        }
    }

    private func expireIdle() {
        let now = ProcessInfo.processInfo.systemUptime
        // A paused player may stop sending RTP for a while without tearing the stream
        // down. Drop only the converter state; a later packet recreates it.
        let expired = streams.filter { now - $0.value.lastAt > 2.0 }.map(\.key)
        guard !expired.isEmpty else { return }
        for id in expired { streams.removeValue(forKey: id) }
        guard streams.isEmpty else { return }
        if let packet = mixer.finish() { emit([packet]) }
        mixer.reset(); startMicros = nil; nextFrame = 0; stopTicker()
        sink?(.music, nil, 0)
    }

    deinit { timer?.cancel() }
}
