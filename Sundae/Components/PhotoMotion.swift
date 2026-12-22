import AVFoundation
import SwiftUI
import UIKit

/// A photo's movement, over its first frame. A clip plays by itself, looping and without sound,
/// while its page is on screen (or waits for a tap on play, when the phone is set not to play
/// videos by themselves), and the speaker turns its sound on. A Live Photo plays once, with its
/// sound, while it's pressed.
struct PhotoMotion: View {
    let video: PhotoVideo
    /// Its page is the one showing.
    let isCurrent: Bool
    /// A finger is held on a Live Photo.
    var pressed = false

    @State private var player: AVPlayer?
    @State private var looper: AVPlayerLooper?
    @State private var muted = true
    @State private var onScreen = true
    @State private var playing = false
    /// Played with a tap where videos don't start by themselves.
    @State private var started = false
    @Environment(\.scenePhase) private var scenePhase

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
                    muted.toggle()
                    player?.isMuted = muted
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
        .onDisappear {
            stop()
            player = nil
            looper = nil
        }
    }

    private func start() {
        // Alongside whatever else is playing, and quiet when the phone is set to silent.
        try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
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
