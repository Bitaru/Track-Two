<p align="center">
  <img src="Packaging/TrackTwo.png" width="112" height="112" alt="Track Two app icon">
</p>

# Track Two

Watch a movie together on one Mac with two pairs of AirPods. Track Two lives in the menu bar and shares sound from your browser or player. You don’t have to choose an app or change where you watch.

Turn on **Conversation** to hear each other without taking off your AirPods. Each listener has separate controls for the Mac audio and partner’s voice they hear. **Lower media during speech** turns the movie down while you talk.

**Only AirPods are supported right now.** We plan to support more headphones in the future. You’ll need a Mac with Apple silicon and macOS 14.2 or later.

## Install and listen

Download the `.dmg` from [Releases](https://github.com/Bitaru/track-two/releases), drag **Track Two** into **Applications**, and open it. If there’s no release yet, [build from source](#build-from-source).

1. Connect both pairs of AirPods to the same Mac. Pause your player.
2. Click Track Two in the menu bar. Choose a different pair for each listener.
3. Click **Start sharing**. Allow system audio access if macOS asks.
4. When you see **Listening together**, start your movie. Turn on **Conversation** only if both listeners agree.
5. Pause your player before you click **Stop sharing**. Sound can return to the Mac speakers.

Ready stays available until you choose **Start sharing**. Closing the panel doesn’t stop active sharing. Once Track Two confirms Stop, the panel returns to Ready with your headphones and levels saved and Conversation off. Reconnecting headphones after an interruption doesn’t restart sharing.

A session lasts up to three hours. Some protected content may play without sound.

## Privacy and updates

Track Two shares **all Mac audio**, including calls and alerts. Conversation uses both headset microphones. Muting keeps the microphones active. Turn Conversation off to stop using them. Track Two may ask for Bluetooth access to reconnect your AirPods.

Audio stays on your Mac. Track Two doesn’t record or upload it. The app saves the selected headphones and mix locally. It uses private temporary files for session status and diagnostics. If the app can’t confirm that a session ended, those files may remain on your Mac.

Official builds with automatic updates check GitHub daily and install updates when you quit. Stop sharing and open **Settings → Updates & Support** to change this or check now. If you have an older release without update controls, install an updated release manually once.

## Build from source

Install Xcode with Swift 6 and select its command line tools in **Xcode → Settings → Locations**. Run these commands in Terminal:

```sh
git clone https://github.com/Bitaru/track-two.git
cd track-two
bash scripts/package.sh --local
open ".local/Track Two.app"
```

This builds the menu bar app for your Mac. You don’t need an Apple Developer account, signing keys, or headphones to build it. The local app has separate settings and no automatic updater. To rebuild, quit it, move `.local/Track Two.app` out of the way, and run the last two commands again.

## Contributing

For a bug, [open an issue](https://github.com/Bitaru/track-two/issues) with your macOS version, AirPods models, steps to reproduce, and what you expected. Omit names, device identifiers, recordings, and raw logs. Please report security issues privately, not in a public issue.

For a change, fork the repository and open a focused pull request. Explain the behavior you changed and how you tested it. Add a regression test for bug fixes. These tests cover sharing, Conversation, and session recovery without using audio devices:

```sh
swift test -Xswiftc -DTRACK_TWO_BETA -Xswiftc -DTRACK_TWO_LOCAL --filter 't60|t61|t62'
```

[ConversationCore](Sources/ConversationCore) contains the listening rules. [LabControl](Sources/LabControl) owns the macOS interface and audio devices. [RealtimeCore](Sources/RealtimeCore) handles audio buffers. The default `bash scripts/package.sh` builds the separate lab app, not the standalone app.

You don’t need the hardware diagnostics to contribute. Do not run live aggregate capture with AirPods and MOMENTUM 4. That combination caused Bluetooth firmware crashes in testing.

## License

Track Two uses the [MIT License](LICENSE).
