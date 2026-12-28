import XCTest
@testable import WorkspaceKit

@MainActor
final class RecordingPlaybackTests: XCTestCase {
  @Observable fileprivate final class Audio: WorkspacePlayback {
    var duration = 75.0
    var currentTime = 0.0
    var isPlaying = false
    var starts = 0
    var participantDuration = 0.0
    func hasAudio(on track: WorkspaceTrack, at time: TimeInterval) -> Bool {
      time >= 0 && time < (track == .microphone ? duration : participantDuration)
    }
    func toggle() { isPlaying.toggle(); if isPlaying { starts += 1 } }
    func seek(to time: TimeInterval) { currentTime = time }
    func stop() { isPlaying = false; currentTime = 0 }
  }

  func testPreciseCueAndMembershipAreCheckedAgainForEveryTap() async throws {
    let project = Model()
    let id = "test"
    let source = WorkspaceRecording(id: id, name: "Обсуждение", date: .now, hasAudio: true)
    let line = WorkspaceLine(time: "01:08", speaker: "Я", text: "Да", key: "68.87#2", track: .microphone)
    let prior = WorkspaceLine(time: "01:08", speaker: "Все", text: "Идём?", key: "68.11#1", track: .participants)
    let later = WorkspaceLine(time: "02:09", speaker: "Все", text: "Позже", key: "129#3", track: .participants)
    var lines = [prior, line, later]
    let audio = Audio()
    var loads = 0
    var allowed = true
    let owner = project.uid
    project.recordingSource = .init(list: { $0 == owner && allowed ? [source] : [] },
      transcript: { _, _ in lines }, player: { project, recording in
        XCTAssertEqual(project, owner)
        XCTAssertEqual(recording, id)
        loads += 1
        return audio
      })
    let active = try XCTUnwrap(project.playback(for: line, in: id, reusing: nil))
    XCTAssertEqual(active.currentTime, 68.87, accuracy: 0.001)
    XCTAssertEqual(audio.starts, 1)
    audio.participantDuration = 69
    XCTAssertNotNil(project.playback(for: prior, in: id, reusing: active))
    XCTAssertEqual(active.currentTime, 68.11, accuracy: 0.001)
    XCTAssertEqual(loads, 1)
    XCTAssertEqual(audio.starts, 1)

    lines[1] = .init(time: line.time, speaker: line.speaker, text: "Нет", key: line.key, track: .microphone)
    XCTAssertNil(project.playback(for: line, in: id, reusing: active))
    XCTAssertFalse(audio.isPlaying)
    XCTAssertNil(project.playback(for: later, in: id, reusing: active))
    XCTAssertEqual(audio.starts, 1)
    allowed = false
    XCTAssertNil(project.playback(for: prior, in: id, reusing: nil))
    XCTAssertEqual(loads, 1)
  }

  func testACueNeedsTheSpeakerTrackEvenIfAnotherTrackIsLongEnough() async {
    let project = Model()
    let source = WorkspaceRecording(id: "a", name: "Архив", date: .now, hasAudio: true)
    let line = WorkspaceLine(time: "00:08", speaker: "участники", text: "Да", key: "8.2#0", track: .participants)
    let audio = Audio()
    project.recordingSource = .init(list: { _ in [source] }, transcript: { _, _ in [line] }, player: { _, _ in audio })
    for duration in [0, 8, 8.2] {
      audio.participantDuration = duration
      XCTAssertFalse(line.canPlay(on: audio))
      XCTAssertNil(project.playback(for: line, in: "a", reusing: audio))
      XCTAssertEqual(audio.starts, 0)
    }
    audio.participantDuration = 10
    XCTAssertTrue(line.canPlay(on: audio))
    XCTAssertNotNil(project.playback(for: line, in: "a", reusing: audio))
    XCTAssertEqual(audio.starts, 1)
  }

  func testBadTimesAndMissingAudioNeverStartPlayback() async {
    let project = Model()
    let source = WorkspaceRecording(id: "a", name: "Без звука", date: .now)
    project.recordingSource = .init(list: { _ in [source] }, player: { _, _ in XCTFail(); return nil })
    for key in ["NaN#1", "inf#2", "-1#2", "#1", "0#0"] {
      let line = WorkspaceLine(time: "00:00", speaker: "Я", text: "Привет", key: key)
      if key != "0#0" { XCTAssertNil(line.offset) }
      XCTAssertNil(project.playback(for: line, in: "a", reusing: nil))
    }
    XCTAssertEqual(WorkspacePlayerBar.time(68.88), "01:08")
    XCTAssertEqual(WorkspacePlayerBar.time(3692), "1:01:32")
    XCTAssertEqual(WorkspacePlayerBar.time(.nan), "–:––")
  }
}
