import Testing
@testable import MusicSample

@Test func smoothOrderTakesTheNearestTempoEachTime() {
    #expect(smoothOrder(from: 100, tempos: [140, 104, 120]) == [1, 2, 0])
}

@Test func smoothOrderCountsHalfTimeAsTheSameBeat() {
    #expect(smoothOrder(from: 80, tempos: [120, 158]) == [1, 0])
}

@Test func smoothOrderLeavesSongsWithoutATempoLast() {
    #expect(smoothOrder(from: nil, tempos: [nil, 90, nil, 92]) == [1, 3, 0, 2])
}
