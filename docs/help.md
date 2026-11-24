# Help and the user manual

SlotIt for Mac bundles an offline manual from `manual/`. The first topic
covers adding a client, booking and moving an appointment, and finding it
again. Reuse this source when the iPhone app adds Help.

## In the app

- Open **SlotIt Help** from the Mac Help menu. The contents page links to
  the first topic. Use the same topics on iPhone, with platform-specific
  steps where the controls differ.
- Start with a contents page and stable topic and section identifiers. Add
  contextual links where Help can explain an actual decision or recovery
  step. Returning from Help should preserve the current screen and edits.
- Make Help keyboard and accessibility friendly. Images have useful alt
  text and use synthetic examples. Keep chapters short and task-focused.
  [User-facing language](user-facing-language.md)

## Build and check

1. Keep the contents, Markdown topics, and any referenced images in
   `manual/`. Use relative links and keep existing topic names and section
   targets stable. Current topics use headings, short paragraphs, and links.
2. Run `python3 tools/validate_manual.py` from the workspace root. It checks
   contents coverage, topic links, section targets, and referenced files.
   The Mac Xcode target runs the same check and copies the manual into
   its app bundle.
3. In an authorized manual pass, update the entries agreed for that pass.
   Capture affected screenshots from a current build with fake clients.
   Stage pictures before replacing the source files and check captions and alt
   text against the result.
4. Build and open Help offline in each affected app. Follow the changed
   links, load the images, and try the steps in the app. Retire backlog items
   after their content is verified in bundled Help.

See the [build guide](building.md#slotit-for-mac) for the app commands.
Track manual work in the
[manual update backlog](manual-update-backlog.md).
