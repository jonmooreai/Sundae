import Foundation
import Testing
@testable import Sundae

/// Clips and Live Photos.
struct PhotoVideoTests {
    private func decode(_ json: String) throws -> Sundae.Photo {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(DTO.Photo.self, from: Data(json.utf8)).model
    }

    @Test func aPhotoFromTheServerCarriesItsMovement() throws {
        let clip = try decode("""
        {"id":"p_1","dump_id":"d_1","order":0,"url":"https://example.com/a.jpg","width":960,"height":540,
         "tags":[],"video_url":"https://example.com/a.mp4","video_seconds":12.4,"live":false}
        """)
        #expect(clip.video == PhotoVideo(source: .remote(URL(string: "https://example.com/a.mp4")!), seconds: 12.4, isLive: false))
        #expect(clip.video?.lengthLabel == "0:12")
        let still = try decode("""
        {"id":"p_2","dump_id":"d_1","order":1,"url":"https://example.com/b.jpg","width":10,"height":10,"tags":[]}
        """)
        #expect(still.video == nil, "a server older than clips sends none")
    }

    @Test func threeClipsAWeekAndLivePhotosDontCount() {
        func photo(_ video: PhotoVideo?) -> DraftPhoto {
            var photo = DraftPhoto(source: .placeholder(seed: 1), width: 10, height: 10)
            photo.video = video
            return photo
        }
        let clip = PhotoVideo(source: .draft("a.mp4"), seconds: 9, isLive: false)
        let live = PhotoVideo(source: .draft("b.mp4"), seconds: 3, isLive: true)
        var draft = DumpDraft(photos: [photo(clip), photo(clip), photo(live), photo(nil)])
        #expect(draft.clipCount == 2)
        #expect(draft.canAddClip)
        draft.photos.append(photo(clip))
        #expect(!draft.canAddClip)
        // A Live Photo turned off goes as a still, with nothing to upload.
        draft.photos[2].keepsMotion = false
        #expect(draft.photos[2].postedVideo == nil)
        #expect(PhotoVideo(source: .draft("x"), seconds: 0.2, isLive: false).lengthLabel == "0:01")
        #expect(PhotoVideo(source: .draft("x"), seconds: 75, isLive: false).lengthLabel == "1:15")
    }

    @Test func aDraftSavedBeforeClipsStillOpens() throws {
        let old = #"{"id":"p_1","source":{"placeholder":{"seed":3}},"width":10,"height":12}"#
        let photo = try JSONDecoder().decode(DraftPhoto.self, from: Data(old.utf8))
        #expect(photo.video == nil)
        #expect(photo.keepsMotion)
        // And one with a clip comes back with it.
        var withClip = photo
        withClip.video = PhotoVideo(source: .draft("a.mp4"), seconds: 4, isLive: true)
        withClip.keepsMotion = false
        let again = try JSONDecoder().decode(DraftPhoto.self, from: JSONEncoder().encode(withClip))
        #expect(again == withClip)
        #expect(again.video?.url == PhotoVideo.draftFolder.appending(path: "a.mp4"))
    }

    @Test func theDemoTakesThreeClipsAndNoMore() async throws {
        let zone = TimeZone(identifier: "America/Indiana/Indianapolis")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let sunday = calendar.date(from: DateComponents(year: 2026, month: 10, day: 25, hour: 12))!
        let clock = SundayClock(now: { sunday }, timeZone: zone)
        let api = MockSundaeAPI(clock: clock)
        _ = try await api.createAccount(ticket: "mock-signup-ticket", username: "", name: nil)
        func clip() -> DraftPhoto {
            var photo = DraftPhoto(source: .placeholder(seed: 2), width: 10, height: 10)
            photo.video = PhotoVideo(source: .remote(URL(string: "https://example.com/c.mp4")!), seconds: 8, isLive: false)
            return photo
        }
        let four = DumpDraft(photos: [clip(), clip(), clip(), clip()])
        await #expect(throws: SundaeError.tooManyClips) { _ = try await api.saveDump(four, weekStart: clock.weekStart()) }
        let three = DumpDraft(photos: [clip(), clip(), clip()])
        let saved = try await api.saveDump(three, weekStart: clock.weekStart())
        #expect(saved.photos.allSatisfy { $0.video?.seconds == 8 })
        #expect(DumpDraft(from: saved).photos.allSatisfy { $0.video != nil }, "editing the week keeps its clips")
    }
}

/// A clip that still says where it was filmed never leaves the phone.
struct ClipPlaceTests {
    private func box(_ type: String, _ body: Data) -> Data {
        var size = UInt32(8 + body.count).bigEndian
        return Data(bytes: &size, count: 4) + Data(type.utf8) + body
    }

    @Test func aPlaceInTheMovieIsFound() {
        let place = Data([0xA9, 0x78, 0x79, 0x7A]) + Data("+40.6+074.0/".utf8)
        let ftyp = box("ftyp", Data("isom".utf8))
        #expect(VideoProcessor.carriesPlace(ftyp + box("moov", box("udta", box("meta", place)))))
        #expect(VideoProcessor.carriesPlace(ftyp + box("moov", Data("com.apple.quicktime.location.ISO6709".utf8))))
        #expect(!VideoProcessor.carriesPlace(ftyp + box("moov", box("mvhd", Data(count: 20)))))
        // The same bytes among the pictures are only pictures.
        #expect(!VideoProcessor.carriesPlace(ftyp + box("mdat", place) + box("moov", Data(count: 12))))
        #expect(!VideoProcessor.carriesPlace(Data("not a movie".utf8)))
    }
}
