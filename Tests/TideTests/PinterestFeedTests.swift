import Foundation
import Testing
@testable import MusicSample

struct PinterestFeedTests {
    private let page = Data("""
    {"resource_response": {"bookmark": "abc", "data": [
      {"id": "1", "type": "pin", "images": {"orig": {"url": "https://i.pinimg.com/originals/aa/bb/cc/one.jpg", "width": 1920, "height": 1080}}},
      {"id": "2", "type": "pin", "is_promoted": true, "images": {"orig": {"url": "https://i.pinimg.com/originals/ad.jpg", "width": 1920, "height": 1080}}},
      {"id": "3", "type": "pin", "images": {"236x": {"url": "https://i.pinimg.com/236x/video.jpg"}}},
      {"id": "4", "type": "story", "title": {"format": "x"}},
      {"id": "5", "type": "pin", "images": "odd"}
    ]}}
    """.utf8)

    @Test func keepsImagePinsOnly() throws {
        let parsed = try PinterestFeed.parse(page)
        #expect(parsed.pins.map(\.id) == ["1"])
        #expect(parsed.pins[0].width == 1920)
        #expect(parsed.bookmark == "abc")
    }

    @Test func endBookmarkMeansLastPage() throws {
        let end = Data(#"{"resource_response": {"bookmark": "-end-", "data": []}}"#.utf8)
        #expect(try PinterestFeed.parse(end).bookmark == nil)
    }

    @Test func skipsPinsTooTallForAWindow() {
        func pin(_ w: Int?, _ h: Int?) -> BoardPin { BoardPin(id: "x", imageURL: URL(string: "https://x")!, width: w, height: h) }
        #expect(PinterestFeed.fitsWindow(pin(1920, 1080)))
        #expect(PinterestFeed.fitsWindow(pin(1200, 1200)))
        #expect(!PinterestFeed.fitsWindow(pin(736, 1308)))
        #expect(PinterestFeed.fitsWindow(pin(nil, nil)))
    }

    @Test func asksForThe1200pxCopy() {
        let url = URL(string: "https://i.pinimg.com/originals/aa/bb/cc/one.jpg")!
        #expect(PinterestFeed.smaller(url).absoluteString == "https://i.pinimg.com/1200x/aa/bb/cc/one.jpg")
    }
}
