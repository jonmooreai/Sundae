import AVFoundation
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A photo's movement, over its first frame. A clip plays by itself, looping and without sound,
/// while its page is on screen (or waits for a tap on play, when the phone is set not to play
/// videos by themselves), and the speaker turns its sound on, for every clip after it too. A
/// Live Photo plays once while it's pressed, with its sound unless the phone is on silent.
struct PhotoMotion: View {
    let video: PhotoVideo
    /// Its page is the one showing.
    let isCurrent: Bool
    /// A finger is held on a Live Photo.
    var pressed = false

    @State private var player: AVPlayer?
    @State private var looper: AVPlayerLooper?
    @State private var onScreen = true
    @State private var playing = false
    /// Played with a tap where videos don't start by themselves.
    @State private var started = false
    @Environment(\.scenePhase) private var scenePhase

    private var sound: ClipSound { .shared }
    private var muted: Bool { !sound.isOn }

    private var shouldPlay: Bool {
        guard isCurrent, onScreen, scenePhase == .active else { return false }
        return video.isLive ? pressed : (UIAccessibility.isVideoAutoplayEnabled || started)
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
                LiveBadge().padding(10)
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
        player.isMuted = video.isLive ? false : muted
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

    /// With sound asked for, a clip plays even with the phone on silent, since a tap on the
    /// speaker means it. Otherwise clips sit quietly alongside whatever else is playing, and
    /// follow the silent switch.
    static func prepareSession(soundOn: Bool) {
        let session = AVAudioSession.sharedInstance()
        if soundOn {
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
        } else {
            try? session.setCategory(.ambient, options: [.mixWithOthers])
        }
    }
}

/// What a finger on a Live Photo is doing: held still long enough to play it, then lifted or
/// moved. `wasHeld` says the lift ended a real hold, so it isn't also a tap.
enum LiveHold {
    case started
    case ended(wasHeld: Bool)
}

/// A finger held still on a Live Photo. It only watches and never claims the touch, the way the
/// two-finger pinch stays out of the way, so a tap still opens the post and a swipe still pages
/// on to the next photo, exactly as on any other photo.
struct LivePress: UIGestureRecognizerRepresentable {
    let changed: (LiveHold) -> Void

    func makeUIGestureRecognizer(context: Context) -> HoldWatcher {
        let watcher = HoldWatcher()
        watcher.changed = changed
        return watcher
    }

    func updateUIGestureRecognizer(_ recognizer: HoldWatcher, context: Context) {
        recognizer.changed = changed
    }

    func handleUIGestureRecognizerAction(_ recognizer: HoldWatcher, context: Context) {}
}

/// Says when one finger has stayed still for a moment, and when it lifts or moves. It never
/// recognizes anything, so it never holds a tap or a swipe back for longer than the touch lasts.
/// How long the finger was down comes from the touch's own times, so a tap that arrives during a
/// busy moment still counts as a tap.
final class HoldWatcher: UIGestureRecognizer {
    static let holdTime: TimeInterval = 0.3
    static let slop: CGFloat = 12

    var changed: ((LiveHold) -> Void)?
    private var origin: CGPoint = .zero
    private var downAt: TimeInterval = 0
    private var holding = false

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first, (event.allTouches?.count ?? 1) == 1 else {
            finish(wasHeld: false)
            return
        }
        origin = touch.location(in: view)
        downAt = touch.timestamp
        perform(#selector(holdReached), with: nil, afterDelay: Self.holdTime, inModes: [.common])
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { return }
        let point = touch.location(in: view)
        if hypot(point.x - origin.x, point.y - origin.y) > Self.slop { finish(wasHeld: false) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let upAt = touches.first?.timestamp ?? downAt
        finish(wasHeld: upAt - downAt >= Self.holdTime)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        finish(wasHeld: false)
    }

    override func reset() {
        super.reset()
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(holdReached), object: nil)
        if holding {
            holding = false
            changed?(.ended(wasHeld: false))
        }
    }

    @objc private func holdReached() {
        guard state == .possible, !holding else { return }
        holding = true
        changed?(.started)
    }

    private func finish(wasHeld: Bool) {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(holdReached), object: nil)
        if holding {
            holding = false
            changed?(.ended(wasHeld: wasHeld))
        }
        if state == .possible { state = .failed }
    }
}

/// The press, on a Live Photo only. Every other photo carries no press at all, so its taps and
/// swipes are exactly as they were: a press that is there but switched off still holds a tap
/// back, waiting to see whether it is a press.
struct HoldToPlay: ViewModifier {
    let isLive: Bool
    let changed: (LiveHold) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isLive {
            content.gesture(LivePress(changed: changed))
        } else {
            content
        }
    }
}

/// "LIVE", where a Live Photo's movement waits to be pressed.
struct LiveBadge: View {
    var body: some View {
        Text("LIVE")
            .font(.caption2.weight(.bold))
            .tracking(0.8)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Color.black.opacity(0.5), in: Capsule())
            .accessibilityLabel("Live Photo. Press and hold to play.")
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
