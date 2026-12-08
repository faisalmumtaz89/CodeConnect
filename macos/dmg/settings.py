# The installer window of CodeConnect-X.Y.Z.dmg, written to the image's .DS_Store by dmgbuild (no Finder, no AppleScript).
#
#   dmgbuild -s macos/dmg/settings.py -D app=/path/CodeConnect.app CodeConnect CodeConnect-X.Y.Z.dmg
#
# The window is 640 x 400 points under Finder's 32 point title bar. background.png and background@2x.png are the
# 640 x 400 artwork; Finder labels icons in black over a picture in light and dark mode alike, so the ground under
# the labels stays light. The mounted volume carries the app's own icon. Paths are relative to the repository root.

app = defines["app"]

files = [app]
symlinks = {"Applications": "/Applications"}
icon = app + "/Contents/Resources/AppIcon.icns"

background = "macos/dmg/background.png"
format = "UDZO"
filesystem = "HFS+"

window_rect = ((200, 400), (640, 432))
icon_size = 128
text_size = 13
icon_locations = {"CodeConnect.app": (170, 182), "Applications": (470, 182)}
