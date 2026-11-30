# How the split view video was made

1. `swiftc -O WindowRecorder.swift -o window-recorder`: films one window to H.264 (needs Screen Recording).
2. Boot two simulators and two emulators, install the demo apps (`../README.md`) and launch them with auto traffic. Start Deckhand on an empty hub window (`open -a path/to/Deckhand.app deckhand://hub`: naming the app keeps the link away from an installed copy).
3. `record_demo.py ./window-recorder take.mp4` plays the story: ⌘-click four devices in, close and open the sidebar, logs, network capture on every device chip, the All switch with Dark and Light, close the right panel, narrow and widen the window. It prints the time of each step. `drive.py` (mouse and keys as synthetic events) lives next to it.
4. `make_video.py take.mp4 lights.png out/` replaces the recording indicator over the traffic lights (`lights.png` is a 2880x1620 screenshot of the same window), paints over the sidebar rows of devices that are not the demo ones, adds the captions and writes `split-view.mp4`, a poster and stills.

The mask and caption times in `make_video.py` are the ones printed by step 3 for one take: update them for another. The Accessibility coordinates in `record_demo.py` are points inside a 1440x810 window.
