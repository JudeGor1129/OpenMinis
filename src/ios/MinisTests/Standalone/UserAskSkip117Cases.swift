// A08: skipping is a per-question result, even for the only question.
let single = try UserAskParser.parse(["questions": [["type": "options", "question": "Pick",
                                                     "options": ["A", "B"], "default": 1]]]).get().questions[0]
let open = try UserAskParser.parse(["questions": [["type": "options", "question": "Comments?"]]]).get().questions[0]
func wizard(_ questions: [UserAskQuestion]) -> PendingAsk {
    PendingAsk(requestId: "skip", sessionId: "s", toolCallId: "t", questions: questions,
               createdAt: now, timeoutMinutes: 5)
}
let legacyAnswer = try JSONDecoder().decode(UserAskAnswer.self, from: Data(#"{"selected":[0],"delegated":false}"#.utf8))
expect(!legacyAnswer.isSkipped, "old v1 answers have no skip flag")
for q in [single, open, input.questions[0], repaired] {
    var one = wizard([q])
    one.setAnswer(UserAskAnswer(selected: [0], otherText: "draft", note: "private", delegated: true,
                                confirmChoice: .approve), at: 0)
    expect(!one.resolveAnswered(source: .app), "a draft cannot resolve an ask")
    expect(one.skip(0, now: now) == .complete && one.resolveAnswered(source: .app), "single skip resolves")
    expect(one.answers == [UserAskAnswer(skipped: true)] && one.dismissReason == nil &&
           one.resultJSON == #"{"results":[{"i":0,"status":"skipped"}]}"#, "skip discards choice, note and default")
    expect(one.skip(0, now: now) == .rejected && !one.resolveTimedOut() && !one.resolveDismissed(.userClosedCard),
           "late taps, close and timer cannot replace skip")
    one.deferred = true
    expect(!UserAskDeferred.sendsAnswer(one), "fully skipped deferred ask does not start a turn")
    expect(one.consume() != nil && one.consume() == nil, "skip is only consumed once")
}

var mixed = wizard([input.questions[0], repaired, open])
mixed.setAnswer(selection, at: 0)
expect(mixed.submit(0, now: now) == .advanced(to: 1), "first answer committed")
mixed.setAnswer(UserAskAnswer(note: "private", confirmChoice: .approve), at: 1)
expect(mixed.skip(1, now: now.addingTimeInterval(10)) == .advanced(to: 2), "skip middle confirm and continue")
let snapshot = mixed
expect(mixed.skip(1, now: now.addingTimeInterval(30)) == .rejected && mixed.submit(0, now: now) == .rejected &&
       mixed.skip(-1, now: now) == .rejected && mixed == snapshot, "stale actions never extend the timer or submit twice")
let encoded = try JSONEncoder().encode(UserAskRecord(ask: mixed, answerMessageId: "outbox"))
let decoded = try JSONDecoder().decode(UserAskRecord.self, from: encoded)
var resumed = decoded.ask
expect(decoded.answerMessageId == "outbox" && resumed == mixed && resumed.submitted == [0, 1] &&
       resumed.currentIndex == 2 && resumed.answers[0] == selection && resumed.answers[1].isSkipped &&
       UserAskNotificationPlan.notifiedIndex(resumed) == 2, "resume past a skip with earlier answers intact")
expect(UserAskRecovery.action(for: decoded, now: now, toolResultInStore: false) == .awaitUser,
       "restored progress waits for remaining answers")
resumed.setAnswer(UserAskAnswer(otherText: "done"), at: 2)
expect(resumed.submit(2, now: now) == .complete && resumed.resolveAnswered(source: .app) &&
       resumed.resultStatuses == [.answered, .skipped, .other], "wire order preserves the other answers")
resumed.deferred = true
let message = UserAskDeferred.answerMessage(resumed)
expect(UserAskDeferred.sendsAnswer(resumed) && message.contains("Text, PDF") && message.contains("skipped") &&
       message.contains("done") && !message.contains("private") && !message.contains("approved"),
       "deferred message contains only committed answers and explicit skip")
