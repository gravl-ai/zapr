// zapr's in-app runtime has no API to call. Linking this library into a debug build of an app
// is enough: it starts by itself and does nothing unless the `zapr` tool set `ZAPR_PORT` for
// the app. It also does nothing outside the iOS Simulator. Do not link it into a release
// build.
