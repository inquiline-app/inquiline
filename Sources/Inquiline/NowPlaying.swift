import AppKit
import MediaPlayer

/// What Android plays shows in the Mac's Now Playing, in the menu bar and Control Center, and
/// its controls, the keyboard's media keys and AirPods drive it: as a phone's lock screen shows
/// and drives whatever app plays. Android's KDE Connect (KDEConnect) already hands a computer
/// every app's media session, as it does a desktop's MPRIS (its MprisReceiver plugin, which
/// reads Android's media sessions as its notification listener): title, artist, position, what
/// the app allows, and it says again each time any of it changes. Album art comes as KDE
/// Connect's payload, asked for each time it changes.
final class NowPlaying {
    static let shared = NowPlaying()

    static let packet = "kdeconnect.mpris"
    static let request = "kdeconnect.mpris.request"

    private struct Player {
        var playing = false
        var info: [String: Any] = [:]
        var since = Date.distantPast
        var artURL = ""
        var art: MPMediaItemArtwork?
    }

    private var players: [String: Player] = [:]
    /// The one shown: as on a phone and the Mac, the one that played last.
    private var current: String?
    private var commandsReady = false

    /// A kdeconnect.mpris packet from Android, on the main thread.
    func received(_ body: [String: Any]) {
        if let list = body["playerList"] as? [String] {
            players = players.filter { list.contains($0.key) }
            for name in list where players[name] == nil {
                players[name] = Player()
                KDEConnect.shared.send(Self.request, ["player": name, "requestNowPlaying": true])
            }
            show()
            return
        }
        guard let name = body["player"] as? String else { return }
        if body["transferringAlbumArt"] as? Bool == true {
            let url = body["albumArtUrl"] as? String ?? ""
            KDEConnect.shared.payload(of: body) { data in
                guard let data, let image = NSImage(data: data) else { return }
                let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                DispatchQueue.main.async { [self] in
                    guard players[name]?.artURL == url else { return }
                    players[name]?.art = art
                    show()
                }
            }
            return
        }
        var player = players[name] ?? Player()
        let playing = body["isPlaying"] as? Bool ?? false
        if playing && !player.playing { player.since = Date() }
        player.playing = playing
        player.info = body
        let url = body["albumArtUrl"] as? String ?? ""
        if url != player.artURL {
            player.artURL = url
            player.art = nil
            if !url.isEmpty { KDEConnect.shared.send(Self.request, ["player": name, "albumArtUrl": url]) }
        }
        players[name] = player
        show()
    }

    /// Android stopped or the connection ended: nothing plays any more.
    func clear() {
        players = [:]
        show()
    }

    private func show() {
        let center = MPNowPlayingInfoCenter.default()
        // The playing one that started last, else the one shown before, else any.
        let playing = players.filter { $0.value.playing }.max { $0.value.since < $1.value.since }?.key
        let name = playing ?? (current.flatMap { players[$0] != nil ? $0 : nil }) ?? players.keys.sorted().first
        current = name
        guard let name, let player = players[name], let title = player.info["title"] as? String, !title.isEmpty else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        prepareCommands()
        let info = player.info
        var shown: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyPlaybackRate: player.playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        let artist = info["artist"] as? String ?? ""
        shown[MPMediaItemPropertyArtist] = artist.isEmpty ? name : artist
        if let album = info["album"] as? String, !album.isEmpty { shown[MPMediaItemPropertyAlbumTitle] = album }
        if let length = info["length"] as? Double, length > 0 {
            shown[MPMediaItemPropertyPlaybackDuration] = length / 1000
            shown[MPNowPlayingInfoPropertyElapsedPlaybackTime] = (info["pos"] as? Double ?? 0) / 1000
        }
        if let art = player.art { shown[MPMediaItemPropertyArtwork] = art }
        center.nowPlayingInfo = shown
        center.playbackState = player.playing ? .playing : .paused

        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = info["canGoNext"] as? Bool ?? false
        commands.previousTrackCommand.isEnabled = info["canGoPrevious"] as? Bool ?? false
        commands.changePlaybackPositionCommand.isEnabled = info["canSeek"] as? Bool ?? false
    }

    /// The Mac's controls go to the app shown, as Android's own media controls would.
    private func prepareCommands() {
        guard !commandsReady else { return }
        commandsReady = true
        let commands = MPRemoteCommandCenter.shared()
        func action(_ command: MPRemoteCommand, _ name: String) {
            command.addTarget { [weak self] _ in
                guard let self, let player = self.current else { return .noActionableNowPlayingItem }
                KDEConnect.shared.send(Self.request, ["player": player, "action": name])
                return .success
            }
        }
        action(commands.playCommand, "Play")
        action(commands.pauseCommand, "Pause")
        action(commands.togglePlayPauseCommand, "PlayPause")
        action(commands.nextTrackCommand, "Next")
        action(commands.previousTrackCommand, "Previous")
        action(commands.stopCommand, "Pause")
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let player = self.current, let event = event as? MPChangePlaybackPositionCommandEvent
            else { return .commandFailed }
            KDEConnect.shared.send(Self.request, ["player": player, "SetPosition": Int(event.positionTime * 1000)])
            return .success
        }
    }
}
