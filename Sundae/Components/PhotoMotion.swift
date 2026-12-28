import AVFoundation
import SwiftUI
import UIKit

/// A photo's movement, over its first frame. A clip plays by itself, looping and without sound,
/// while its page is on screen (or waits for a tap on play, when the phone is set not to play
/// videos by themselves), and the speaker turns its sound on, for every clip after it too. A
/// Live Photo moves once, quietly, as it comes into view, the way Photos does, and a tap on LIVE
/// plays it again with its sound (unless the phone is on silent). Nothing here listens to the
/// photo itself, so a tap on it and a swipe across it do just what they do on any photo.
struct PhotoMotion: View {
    let video: PhotoVideo
    /// Its page is the one showing.
    let isCurrent: Bool
    /// Goes up by one to play a Live Photo again, for VoiceOver's "Play Live Photo".
    var replay = 0

    @State private var player: AVPlayer?
    @State private var looper: AVPlayerLooper?
    @State private var onScreen = true
    @State private var playing = false
    /// Played with a tap where videos don't start by themselves.
    @State private var started = false
    /// A Live Photo's one run through, and whether it has its sound.
    @State private var liveRun = false
    @State private var liveSound = false
    /// Counts runs, so starting one again restarts the wait for its end.
    @State private var liveRuns = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sound: ClipSound { .shared }
    private var muted: Bool { !sound.isOn }

    /// Its page is showing, at least half on screen, with the app open.
    private var inView: Bool { isCurrent && onScreen && scenePhase == .active }

    private var shouldPlay: Bool {
        guard inView else { return false }
        return video.isLive ? liveRun : (UIAccessibility.isVideoAutoplayEnabled || started)
    }

    var body: some View {
        ZStack {
            if let player {
                PlayerLayer(player: player)
                    .opacity(playing ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topLeading) {
            if video.isLive {
                Button { playLive(withSound: true) } label: {
                    LiveBadge(isPlaying: playing)
                        .padding(10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play Live Photo")
            }
        }
        .overlay(alignment: .topTrailing) {
            if !video.isLive, !playing {
                Text(video.lengthLabel)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(Color.black.opacity(0.5), in: Capsule())
                    .padding(10)
                    .accessibilityHidden(true)
            } else if !video.isLive {
                Button {
                    sound.toggle()
                    Haptics.light()
                } label: {
                    Icon(muted ? Glyph.soundOff : Glyph.soundOn, weight: .bold, size: 15)
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .padding(10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(muted ? "Turn sound on" : "Turn sound off")
            }
        }
        .overlay {
            if !video.isLive, !shouldPlay, isCurrent, !UIAccessibility.isVideoAutoplayEnabled {
                Button { started = true } label: {
                    Icon(Glyph.play, weight: .fill, size: 24)
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Color.black.opacity(0.5), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play clip")
            }
        }
        // On screen in the feed's own scroll: at least half of it showing.
        .onGeometryChange(for: Bool.self) { proxy in
            guard let bounds = proxy.bounds(of: .scrollView(axis: .vertical)) else { return true }
            let shown = CGRect(origin: .zero, size: proxy.size).intersection(bounds)
            return !shown.isNull && shown.height >= proxy.size.height * 0.5
        } action: { visible in
            onScreen = visible
        }
        .onChange(of: shouldPlay, initial: true) { _, play in
            play ? start() : stop()
        }
        // A Live Photo moves once as it comes into view, unless the phone asks for less motion
        // or for videos not to play by themselves.
        .onChange(of: inView, initial: true) { _, here in
            guard video.isLive else { return }
            if here, !reduceMotion, UIAccessibility.isVideoAutoplayEnabled {
                playLive(withSound: false)
            } else if !here {
                liveRun = false
            }
        }
        .onChange(of: replay) { _, _ in
            if video.isLive, isCurrent { playLive(withSound: true) }
        }
        // The run ends when the movement does; a new run starts the wait again.
        .task(id: liveRuns) {
            guard video.isLive, liveRun else { return }
            try? await Task.sleep(for: .seconds(min(max(video.seconds, 1), PhotoVideo.maxLiveSeconds) + 0.15))
            if !Task.isCancelled { liveRun = false }
        }
        .onChange(of: sound.isOn) { _, on in
            guard !video.isLive else { return }
            player?.isMuted = !on
        }
        .onDisappear {
            stop()
            player = nil
            looper = nil
        }
    }

    private func playLive(withSound: Bool) {
        liveSound = withSound
        liveRuns += 1
        if liveRun {
            // Already moving: start it again from the top.
            player?.seek(to: .zero)
            player?.isMuted = !withSound
            player?.play()
        } else {
            liveRun = true
        }
    }

    private func start() {
        ClipSound.prepareSession(soundOn: sound.isOn)
        if player == nil {
            let item = AVPlayerItem(url: video.url)
            if video.isLive {
                player = AVPlayer(playerItem: item)
            } else {
                let queue = AVQueuePlayer()
                looper = AVPlayerLooper(player: queue, templateItem: item)
                player = queue
            }
        }
        guard let player else { return }
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.isMuted = video.isLive ? !liveSound : muted
        if video.isLive { player.seek(to: .zero) }
        player.play()
        withAnimation(.easeOut(duration: 0.2)) { playing = true }
    }

    private func stop() {
        player?.pause()
        withAnimation(.easeOut(duration: 0.2)) { playing = false }
        if !video.isLive { started = false }
    }
}

/// Whether clips play with sound: off to begin with, and once turned on, on for every clip until
/// the app closes, as people expect from other apps.
@MainActor
@Observable
final class ClipSound {
    static let shared = ClipSound()
    private(set) var isOn = false

    func toggle() {
        isOn.toggle()
        Self.prepareSession(soundOn: isOn)
    }

    /// Audio changes wait their turn here, off the main thread: the first one on a phone can
    /// take a moment, and the feed shouldn't stop for it.
    private static let audio = DispatchQueue(label: "sundae.clip-sound", qos: .userInitiated)

    /// With sound asked for, a clip plays even with the phone on silent, since a tap on the
    /// speaker means it. Otherwise clips sit quietly alongside whatever else is playing, and
    /// follow the silent switch.
    static func prepareSession(soundOn: Bool) {
        audio.async { ClipSound.apply(soundOn: soundOn) }
    }

    nonisolated private static func apply(soundOn: Bool) {
        let session = AVAudioSession.sharedInstance()
        if soundOn {
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
        } else {
            try? session.setCategory(.ambient, options: [.mixWithOthers])
        }
    }
}

/// "LIVE", in the corner of a Live Photo; a tap on it plays the movement again.
struct LiveBadge: View {
    var isPlaying = false

    var body: some View {
        Text("LIVE")
            .font(.caption2.weight(.bold))
            .tracking(0.8)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Color.black.opacity(isPlaying ? 0.7 : 0.5), in: Capsule())
            .animation(.easeOut(duration: 0.2), value: isPlaying)
    }
}

/// AVPlayer's own layer, filling the frame the way the photo under it does.
private struct PlayerLayer: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        // Not something to find or touch: the photo's page around it is.
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
