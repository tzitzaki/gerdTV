/// gerdTV's AVPlayer engine: the native plugin answers on this channel (darwin/Classes/GerdtvAvPlayerPlugin.swift).
/// The player built on it is app/lib/player/av_player.dart.
library;

const avPlayerChannel = 'gerdtv/avplayer';

/// The native view with AVPlayer's picture (UiKitView on iOS, AppKitView on macOS): the AVPlayerLayer that
/// Picture-in-Picture lifts and gives back.
const avPlayerViewType = 'gerdtv/avplayer/view';
