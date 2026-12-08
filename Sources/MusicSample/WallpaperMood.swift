import Foundation
import ImageIO
import Vision
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Picks a board picture for a song's mood: Vision tags each picture once ("sky", "night",
/// "snow"), and Apple's on-device model picks the tags that fit the song from its title,
/// artist and album. Without Apple Intelligence there is no pick and the colour match runs.
enum WallpaperMood {
    /// Each picture's tags, measured once and kept on disk per board.
    static func labels(for files: [URL], boardID: String) -> [String: [String]] {
        let key = "board-labels-" + boardID
        var known = DiskCache.load([String: [String]].self, key) ?? [:]
        var measured = false
        for file in files where known[file.lastPathComponent] == nil {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 360,
                  ] as CFDictionary) else { continue }
            let request = VNClassifyImageRequest()
            try? VNImageRequestHandler(cgImage: thumb).perform([request])
            known[file.lastPathComponent] = (request.results ?? [])
                .filter { $0.confidence >= 0.2 }.prefix(8).map(\.identifier)
            measured = true
        }
        if measured { DiskCache.save(known, key) }
        return known
    }

    /// The picture whose tags fit the song's best, picking among the three best so the same
    /// one doesn't always win. Rare tags count more: on a board of skies, "sky" says little
    /// and "snow" a lot. Tags on more than 40% of the pictures don't count at all.
    /// nil when nothing fits or the model can't answer.
    static func pick(for song: Song, files: [URL], boardID: String, avoiding current: String) async -> URL? {
        let labels = labels(for: files, boardID: boardID)
        let count = Double(max(1, labels.count))
        let seenOn = Dictionary(labels.values.flatMap { Set($0) }.map { ($0, 1.0) }, uniquingKeysWith: +)
        let weight = seenOn.filter { $0.value / count <= 0.4 }.mapValues { log(count / $0) }
        let vocabulary = Set(weight.keys)
        guard !vocabulary.isEmpty else { return nil }
        let key = "mood-\(boardID)-\(song.id)"
        let words: Set<String>
        if let cached = DiskCache.load([String].self, key) {
            words = Set(cached)
        } else {
            guard let picked = await moodWords(song, vocabulary: vocabulary.sorted()) else { return nil }
            words = Set(picked).intersection(vocabulary)
            DiskCache.save(Array(words), key)
        }
        let scored = files.filter { $0.path != current }
            .map { file in (file, Set(labels[file.lastPathComponent] ?? []).intersection(words).reduce(0) { $0 + weight[$1, default: 0] }) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
        return scored.prefix(3).randomElement()?.0
    }

    private static func moodWords(_ song: Song, vocabulary: [String]) async -> [String]? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            return await MoodPlanner.withDeadline(10) { await asked(song, vocabulary: vocabulary) }
        }
        #endif
        return nil
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    private static func asked(_ song: Song, vocabulary: [String]) async -> [String]? {
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let session = LanguageModelSession(instructions: """
            You choose a background picture for a song. From the list of picture tags, pick \
            up to five whose scenery and feeling suit the song, judging by its title, artist \
            and album: a calm piano piece suits "sky" or "water", an energetic track suits \
            "city" or "night". Only use tags from the list.
            """)
        let ask = "Title: \(song.title)\nArtist: \(song.artist)\nAlbum: \(song.album)\n\nTags: "
            + vocabulary.joined(separator: ", ")
        let options = GenerationOptions(maximumResponseTokens: 80)
        return try? await session.respond(to: ask, generating: WallpaperTags.self, options: options).content.tags
    }
    #endif
}

#if canImport(FoundationModels)
@available(macOS 26, *)
@Generable
struct WallpaperTags {
    var tags: [String]
}
#endif
