# Android app

Kotlin and Jetpack Compose, for Android 12 or later. It has the same features as the iPhone app, except that **the scanner and sorting out unknown products are not built yet**.

## Building

Install [Android Studio](https://developer.android.com/studio) with the SDK for Android 17, and set two variables if they are not set yet. On Windows, in Git Bash:

    export JAVA_HOME="C:/Program Files/Android/Android Studio/jbr"
    export ANDROID_HOME="$LOCALAPPDATA/Android/Sdk"

Then, in the repository:

    just test-android      # unit tests and lint
    just install-android   # build and install on the connected phone or emulator

Debug builds skip signing in when they are started with extras:

    adb shell am start -S -n com.paulgessinger.tinkeeper/.MainActivity --ez examples true
    adb shell am start -S -n com.paulgessinger.tinkeeper/.MainActivity --es server http://10.0.2.2:8377 --es token <token>

`10.0.2.2` is the computer as seen from the emulator. The token comes from `just dev-token`.

From Android 17 on, the user has to allow connections to the home network, so the app asks for that when the server's address is a local one.

Release builds are not signed yet.

## Licences of included files

- `app/src/main/res/font/roboto_flex_wide.ttf` is a wide, reduced version of [Roboto Flex](https://github.com/googlefonts/roboto-flex), under the [SIL Open Font License](licenses/RobotoFlex-OFL.txt).
- The `ic_*` icons in `app/src/main/res/drawable`, except for `ic_launcher_*`, are [Material Symbols](https://github.com/google/material-design-icons) by Google, under the [Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0).
