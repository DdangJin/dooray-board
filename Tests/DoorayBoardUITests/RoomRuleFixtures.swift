import DoorayBoardCore

private let uiRoomRuleAccount = String(repeating: "a", count: 64)

func uiRoomRuleKey(_ roomID: String) -> String {
    RoomRuleTarget.accountKey(roomID, accountDiscriminator: uiRoomRuleAccount)
}

func uiRoomRuleTarget(_ roomID: String) -> RoomRuleTarget {
    RoomRuleTarget(key: uiRoomRuleKey(roomID))!
}

extension DoorayNotification {
    func withUIRoomRuleAccount() -> Self {
        var item = self
        item.accountDiscriminator = uiRoomRuleAccount
        return item
    }
}
