<p align="center">
  <img src="Packaging/TrackTwo.png" width="112" height="112" alt="Track Two app icon">
</p>

# Track Two

I made Track Two so we could watch movies together on long flights, sharing one Mac but wearing our own headphones. Half the fun is being able to ask “What else have we seen that actor in?” without pausing the movie or pulling out an earbud.

Pick both pairs of Bluetooth headphones in Track Two’s menu bar panel and play the movie in your usual browser or player. You can each set your own volume. Track Two remembers both pairs and your levels for the flight home.

With **Conversation** on, you can hear each other through your AirPods. If the movie’s too loud for you to hear your partner, turn up **Partner’s voice** under *your* headphones. It won’t change what they hear.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Packaging/TrackTwoConversationDark.png">
    <img src="Packaging/TrackTwoConversation.png" width="390" alt="Track Two sharing Mac audio with Alex’s AirPods Pro and Sam’s AirPods, with Conversation on and separate movie and voice volumes for each listener">
  </picture>
</p>

## Which headphones work?

**Conversation needs two pairs of AirPods for now.** If either of you uses non-Apple headphones, or Track Two can’t identify both pairs as AirPods, Conversation stays off. Neither microphone is used.

Starting with Track Two 0.1.5, you can try sharing the movie audio with other Bluetooth headphones. Playback worked with AirPods and Sennheiser MOMENTUM 4 in our test. Support for non-Apple headphones is still experimental.

## Before you fly

You’ll need a Mac with Apple silicon and macOS 14.2 or later. [Download the latest release](https://github.com/Bitaru/track-two/releases/latest), open the `.dmg`, drag **Track Two** into **Applications**, and open it.

1. Connect both pairs of headphones to the Mac. Leave the movie paused.
2. Click Track Two in the menu bar and choose one pair for each person.
3. Click **Start sharing**. Allow system audio access if macOS asks.
4. When you see **Listening together**, press play. If you both want to chat, turn on **Conversation**. You can also enable **Lower media during speech** to turn the movie down automatically when you talk.

Try a few minutes of your movie before takeoff. Some protected videos play without sound. A session lasts up to three hours.

You can close the panel while you watch. **Pause the movie before you click Stop sharing** so the sound doesn’t spill out of the Mac speakers. If a pair disconnects, reconnect it and start sharing again. Conversation stays off until you turn it back on.

## What gets shared?

Both of you hear **all Mac audio**, including calls and alerts. **Mute voices** silences the conversation but keeps both microphones on. Turn **Conversation** off to stop using them.

Audio stays on your Mac. Track Two doesn’t record or upload it. It may ask for Bluetooth access to reconnect your headphones. It saves your headphone choices and volume levels locally. Private files used for session status and diagnostics can remain on your Mac if the app can’t confirm that sharing stopped.

## Updates

Official builds with automatic updates check GitHub daily and install updates when you quit. To change this or check now, stop sharing and open **Settings → Updates & Support**. If your version doesn’t have update controls, download the latest release manually.

## Build from source

Install Xcode with Swift 6 and select its command line tools in **Xcode → Settings → Locations**. Run these commands in Terminal:

```sh
git clone https://github.com/Bitaru/track-two.git
cd track-two
bash scripts/package.sh --local
open ".local/Track Two.app"
```

You don’t need an Apple Developer account, signing keys, or headphones to build the app. The local build has its own settings and doesn’t update automatically. To rebuild, quit it, move `.local/Track Two.app` out of the way, and run the last two commands again.

## Contributing

Found a bug? [Open an issue](https://github.com/Bitaru/track-two/issues) with your macOS version, both headphone models, what you tried, and what happened. Leave out names, device identifiers, recordings, and raw logs. Please report security issues privately.

For pull requests, explain what changed and how you tested it. Include a regression test for bug fixes. You can test sharing, Conversation, and session recovery without headphones:

```sh
swift test -Xswiftc -DTRACK_TWO_BETA -Xswiftc -DTRACK_TWO_LOCAL --filter 't60|t61|t62'
```

[ConversationCore](Sources/ConversationCore) contains the listening rules. [LabControl](Sources/LabControl) owns the macOS interface and audio devices. [RealtimeCore](Sources/RealtimeCore) handles audio buffers. The default `bash scripts/package.sh` builds the separate lab app, not the standalone app.

You don’t need the hardware diagnostics to contribute. Do not run live aggregate capture with AirPods and MOMENTUM 4. That combination caused Bluetooth firmware crashes in testing.

## License

Track Two uses the [MIT License](LICENSE).
