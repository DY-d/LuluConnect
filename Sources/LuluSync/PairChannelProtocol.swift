import Foundation
import LuluCore

/// App-facing pair channel contract（docs/direct-v1.md §3）. `PairChannel`（Firebase / 噜噜中转）与
/// `DirectPairChannel`（V1 Direct P2P）都符合它; UI 只依赖这个协议, 不接触具体实现.
/// 所有回调都在主 actor 投递.
@MainActor
public protocol PairChannelProtocol: AnyObject {
    // 回调
    var onMessage: ((_ message: Message, _ live: Bool) -> Void)? { get set }
    var onPartnerOnline: ((Bool) -> Void)? { get set }
    var onConnection: ((PairChannel.ConnectionState) -> Void)? { get set }
    var onPartnerDND: ((DNDStatus?) -> Void)? { get set }
    var onPartnerFocus: ((FocusStatus?) -> Void)? { get set }
    var onPartnerPresence: ((PresenceInfo?) -> Void)? { get set }
    var onPartnerIdentity: ((PartnerIdentity) -> Void)? { get set }
    var onSeatClash: ((Bool) -> Void)? { get set }
    var onSendFailed: ((Message) -> Void)? { get set }
    var onMessagesFolded: ((_ count: Int) -> Void)? { get set }

    // 我的状态（发布给对端）
    var dnd: DNDStatus? { get set }

    // 只读状态
    var connectionState: PairChannel.ConnectionState { get }
    var partnerPresence: PresenceInfo? { get }
    var partnerNeverSeen: Bool { get }
    var partnerFocus: FocusStatus? { get }
    var partnerIdentity: PartnerIdentity { get }

    func setIdentity(character: PetCharacter, mode: PairMode, device: String)
    func setAppVersion(_ version: String?)
    func setPlace(_ place: WeatherPlace?)
    func setLook(_ look: PresenceLook?)
    func setFocus(_ focus: FocusStatus?)

    // 生命周期
    func start()
    func stop()
    func signOffBlocking(timeout: TimeInterval)
    func resumeAfterSignOff()

    // 动作
    @discardableResult func send(_ message: Message) -> Message
    func markRead(_ message: Message)
    func partnerReach(connected: Bool) -> PartnerReach
    func refreshPartnerPresence(timeout: TimeInterval) async -> Bool?
    func refreshPartnerPresenceNow(timeout: TimeInterval, completion: @escaping @MainActor (Bool?) -> Void)
}

public extension PairChannelProtocol {
    /// `PairChannel` 的默认超时（1.5s）; 协议要求不带默认值, 这里补一个无参便捷形式给 UI 用.
    func signOffBlocking() { signOffBlocking(timeout: 1.5) }
    func refreshPartnerPresence() async -> Bool? { await refreshPartnerPresence(timeout: 1.5) }
    func refreshPartnerPresenceNow(completion: @escaping @MainActor (Bool?) -> Void) {
        refreshPartnerPresenceNow(timeout: 2, completion: completion)
    }
}
