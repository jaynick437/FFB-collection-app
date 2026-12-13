# FFB Collection Tracker — Web

This is a separate Flutter Web build of the FFB Fruit Collection app. It uses
the same app screens, map layers, and collection workflows as the mobile
project. The original mobile project is not modified.

## Run locally

From this folder:

```powershell
flutter pub get
dart run sqflite_common_ffi_web:setup
flutter run -d chrome
```

The SQLite web setup downloads the WebAssembly engine and creates the worker
files in `web/`. Keep these files with the project so they are included in web
builds.

## Build locally

```powershell
flutter build web --release
```

The production files are written to `build/web`.

## Publish with GitHub Pages

1. Create an empty GitHub repository for this web project (for example,
   `ffb-web-version`).
2. From PowerShell in this folder, connect it and push the `main` branch:

   ```powershell
   git remote add origin https://github.com/<username>/<repository>.git
   git add .
   git commit -m "Add FFB web app" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
   git push -u origin main
   ```

3. In the repository, open **Settings → Pages** and set the build/deployment
   source to **GitHub Actions**.
4. The workflow in `.github/workflows/deploy.yml` builds and deploys the app on
   each push to `main`. The site URL appears under the workflow's deployment
   environment. For a standard repository it will look like
   `https://<username>.github.io/<repository>/`.

The workflow builds with the repository path as its base URL, keeps the full
Material icon font for reliable mobile-browser rendering, and generates the
SQLite WebAssembly support files before building. GitHub Pages serves the app
over HTTPS, which mobile browsers require for location access. Users can
optionally add the hosted app to their home screen from their browser's menu.

The map caches plot and road geometry, but only passes features intersecting
the active viewport to Flutter Map. Camera movement updates that viewport
selection after a short debounce, reducing mobile CPU use without changing the
map engine or stored geometry.

Local collection data is stored in the browser's IndexedDB database, separate
from the mobile app's SQLite database. Data can be shared through the app's
server sync when configured; it is not copied directly between devices. Map
tiles and server sync need a network connection.

GitHub Pages is public: visitors can download the compiled app and bundled
plot/road GeoJSON. The app's Logger/Collector selection is not authentication.
Only publish if the map data is okay to expose, and ensure server-side access
controls are configured for any synced data.

## Browser differences

Phone GPS is available when the user grants browser location permission.
Native compass and step-counter dead reckoning are unavailable in this web
build, so field positioning depends on browser GPS.
