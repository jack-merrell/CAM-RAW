# RAW

RAW is a native iPhone camera app for shooting RAW stills with manual controls. It captures Bayer RAW by default. The format button cycles through RAW, Apple ProRAW, HEIC, and JPEG where supported. Original files save directly to Apple Photos.

## Features

- Manual shutter speed, ISO, focus and aperture where supported, plus exposure compensation and exposure lock.
- Tap to focus, switch between compatible rear lenses, and use flash when available.
- A live viewfinder with a motion-based level in portrait and landscape. Use **Settings → Apps → RAW → Grid** to show or hide the rule-of-thirds overlay.
- Optional location, altitude, camera heading, and photographer credit in new photos. The app remembers your photo location toggle and last selected format between launches.
- Sequential filenames such as `0000-RAW.dng`, `0001-RAW-ProRAW.dng`, `0002-RAW-HEIC.heic`, and `0003-RAW-JPG.jpg`, with suffixes for exposure lock, manual focus and flash. Press and hold the reset icon in the camera controls and choose **Reset File Numbering** to start at `0000` again.

## Run on an iPhone

You’ll need Xcode with the iOS 27 SDK or later and an iPhone running iOS 27.0 or later with a rear camera that supports Bayer RAW. Test capture on a physical iPhone.

1. Clone the repository and open the project.

   ```sh
   git clone https://github.com/jack-merrell/CAM-RAW.git
   cd CAM-RAW
   open RAW-CAM.xcodeproj
   ```

2. Select your iPhone as the run destination for the `RAW` scheme. If you’re signing with your own Apple Developer team, set `DEVELOPMENT_TEAM` and a unique `PRODUCT_BUNDLE_IDENTIFIER` in `RAW-CAM/App.xcconfig`.
3. Build and run. Allow camera access to shoot and Photos access to save. Enable **Photo location** in the camera controls if you want to geotag new shots.

## Lock Screen

Open RAW once and allow it to use the camera and add photos. Press and hold the Lock Screen, tap **Customize → Lock Screen**, and add **RAW Camera** from the controls gallery. The locked camera saves photos directly to Photos with timestamped filenames. If Photos is unavailable, the photos stay queued. Use the open-lock button to open RAW and finish importing them.
