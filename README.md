# RAW-CAM

RAW-CAM is a native iPhone camera app for shooting RAW stills with manual controls. It captures Bayer RAW by default, offers Apple ProRAW on supported camera setups, and saves the original DNG files directly to Apple Photos.

## Features

- Manual shutter speed, ISO, focus and aperture where supported, plus exposure compensation and exposure lock.
- Tap to focus, switch between compatible rear lenses, and use flash when available.
- A live viewfinder with a motion-based level in portrait and landscape.
- Optional location and camera heading in photo metadata when available.
- Sequential filenames such as `0000-RAWCAM-RAW.dng`, with suffixes for exposure lock, manual focus and flash. Use **Settings → Apps → RAW-CAM → Reset File Numbering** to start the sequence at `0000` again.

## Run on an iPhone

You’ll need Xcode with the iOS 27 SDK or later and an iPhone running iOS 27.0 or later with a rear camera that supports Bayer RAW. Test capture on a physical iPhone.

1. Clone the repository and open the project.

   ```sh
   git clone https://github.com/jack-merrell/CAM-RAW.git
   cd CAM-RAW
   open RAW-CAM.xcodeproj
   ```

2. Select your iPhone as the run destination for the `RAW-CAM` scheme. If you’re signing with your own Apple Developer team, set `DEVELOPMENT_TEAM` and a unique `PRODUCT_BUNDLE_IDENTIFIER` in `RAW-CAM/App.xcconfig`.
3. Build and run. Allow camera access to shoot and Photos access to save. Enable **Photo location** in the camera controls if you want to geotag new shots.
