xcodebuild -project SlotIt.xcodeproj -scheme SlotIt \
  -destination 'platform=macOS' -derivedDataPath .build/mac build &&
open .build/mac/Build/Products/Debug/SlotIt.app