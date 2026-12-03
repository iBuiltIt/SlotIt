# Help and the user manual

SlotIt for Mac bundles offline Help from `manual/`. Reuse this source when
the iPhone app adds Help.

## In the app

- Open **SlotIt Help** from the Mac Help menu. Use the same topics on
  iPhone, with platform-specific steps where the controls differ.
- Start with a contents page and stable topic and section identifiers. Add
  contextual links where Help can explain an actual decision or recovery
  step. Returning from Help should preserve the current screen and edits.
- **Search Help** searches every chapter from any page. **⌘F** focuses the
  box. Opening a result keeps the query visible. **Previous** and **Next**
  move between matching sections, as do **⌥←** and **⌥→**. **Results**
  returns to the list with the last match selected and in view. **Contents**
  opens the index and ends the search. Clearing the field returns to the
  current article. Help shows compact picture previews. Select a picture
  to enlarge it and use **Close** or Escape to resume reading in place.
- Make Help keyboard and accessibility friendly. Images have useful alt
  text and use synthetic examples. Keep chapters short and task-focused.
  [User-facing language](user-facing-language.md)

## Build and check

1. Keep the contents, Markdown topics, and any referenced images in
   `manual/`. Use relative links and keep existing topic names and section
   targets stable. For an inline picture, put
   `![Description](images/file.png "Caption")` in its own paragraph.
2. Run `python3 tools/validate_manual.py` from the workspace root. It checks
   contents coverage, topic links, section targets, and referenced files.
   The Mac Xcode target runs the same check, bundles the Markdown source,
   and writes the validated paragraphs, headings, section targets, and pictures to
   `HelpTopics.json` for the Help window.
3. In an authorized manual pass, update the entries agreed for that pass.
   Capture affected screenshots from a current build with fake clients.
   Keep the pointer and its highlight out of the picture. Capture Mac
   sheets and menus as PNGs with transparent corners. For a sheet with a
   window ID, use `screencapture -x -a -o -l <id> <file.png>`. If capturing
   a translucent menu on its own makes it look dim, keep the on-screen
   colors inside the menu’s native outline.
   Stage pictures before replacing the source files and check captions and alt
   text against the result.
4. Build and open Help offline in each affected app. Follow the changed
   links and try the steps in the app. View each replacement picture in
   its chapter and click to enlarge it. Check that its controls and caption
   match the current screen before closing the backlog item.

See the [build guide](building.md#slotit-for-mac) for the app commands.
Track manual work in the
[manual update backlog](manual-update-backlog.md).
