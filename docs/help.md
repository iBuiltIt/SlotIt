# Help and the user manual

[Mac Help](../manual/mac/index.md) and [iPhone Help](../manual/ios/index.md)
have separate chapters and illustrations. Both are available offline.

## In the app

- On Mac, choose **Help → SlotIt Help**. **⌘F** focuses **Search Help**.
  **Option–Left** and **Option–Right** move between matching sections.
  Click a picture to enlarge it and close it with **Escape** or **Close**.
- On iPhone, tap **Menu → Settings → Help**. Tap a search match, then
  **Previous** or **Next** to move between matches. Use the lower-left
  arrows to retrace chapter navigation. Tap **Enlarge Picture** and
  **Close** to return to the article.
- In either app, **Results** returns to the last selected match. **Contents**
  opens the index and ends the search. Returning from Help preserves
  the current screen and edits.

## Build and check

1. Edit chapters and screenshots under `manual/mac/` or `manual/ios/`.
   Use the controls, labels, and images from that app. Keep chapter
   filenames and existing section targets stable. Use local links and
   put each picture in its own paragraph with alt text and a caption.
   Use the form `![Description](images/file.png "Caption")` and name
   iPhone pictures with the `ios-` prefix.
2. From the workspace root run both source checks for a change that affects
   both editions.

   ```sh
   python3 tools/validate_manual.py --platform mac
   python3 tools/validate_manual.py --platform ios
   ```

3. Build each affected scheme using the [build guide](building.md).
   The **SlotIt** target builds Mac Help. **SlotIt iPhone** builds iPhone
   Help. Each runs the corresponding command with
   `--bundle-resources <app-resources-directory>`. It validates the contents,
   offline links, section targets, and picture references, checks iPhone copy for
   Mac shortcuts and mouse instructions, and packages one `HelpTopics.json`
   and its referenced pictures.
4. Open the affected topics in each verification app and follow the steps
   with fake data. Check navigation and search and enlarge each replacement
   picture. Close a [backlog entry](manual-update-backlog.md) after the revised
   steps and pictures pass in bundled Help.

## Capture and check pictures

Use the app’s current interface and synthetic names. Move the pointer out
of the capture and keep menus, headings, and buttons needed for the task.
Stage the picture and compare its caption and alt text with what it shows.

### Mac

Capture the window or sheet without its desktop background or drop shadow.
If it has a window ID, start with:

```sh
screencapture -x -a -o -l <id> <file.png>
```

Inspect the result. If a menu or alert loses its normal colors when
captured by itself, capture it in place and mask it to its actual outline.
Leave the native edge inside the outline and set pixels outside it,
including shadow and fringe pixels, to zero alpha. An image cropped
straight through the content ends at the crop. It needs no added border.

### iPhone

Capture the Simulator screen or crop a Device Hub capture to the phone
viewport. Keep system indicators that are visible in the viewport.
If you’re illustrating a sheet on its own, remove its dimmed surround
along the sides as well as in the corners.

For a light capture that needs a mask, run the preparation tool with
separate input and output paths.

```sh
swift tools/prepare_help_phone_png.swift sheet raw.png trimmed.png
```

Use `sheet` for a light modal over a dimmed backdrop, `device` for a light
screen with a dark surround, and `screen` for a rectangular viewport that
needs rounded corners. If the tool can’t trace the actual outline, use
an editor that preserves PNG transparency.

For either app, check the staged PNG over light and dark backgrounds at
reading size. Inspect all sides for a solid border, shadow or fringe and
verify that no control is clipped. Check the alpha of pixels outside the
outline. A PNG can have an alpha channel and still have an opaque frame.
