#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
sign_identity=${PULSEDECK_SIGN_IDENTITY:--}
weather_entitlements=${PULSEDECK_WEATHERKIT_ENTITLEMENTS:-}
weather_profile=${PULSEDECK_WEATHERKIT_PROFILE:-}
bundle_id=${PULSEDECK_WEATHERKIT_BUNDLE_ID:-}
willy_weather_attribution=${PULSEDECK_WILLYWEATHER_ATTRIBUTION_DIR:-}
release_version=${PULSEDECK_VERSION:-0.1.0}
release_build=${PULSEDECK_BUILD:-1}
release_feed=${PULSEDECK_RELEASE_FEED_URL:-}
sparkle_framework=${PULSEDECK_SPARKLE_FRAMEWORK:-}
sparkle_feed=${PULSEDECK_SPARKLE_FEED_URL:-}
sparkle_public_key=${PULSEDECK_SPARKLE_PUBLIC_KEY:-}
if [[ ! "$release_version" =~ ^[0-9]+(\.[0-9]+){2}$ || ! "$release_build" =~ ^[1-9][0-9]*$ ||
      ( -n "$release_feed" && ! "$release_feed" =~ ^https://[^[:space:]/]+ ) ]]; then
    printf '%s\n' 'Supply a three-part release version, a positive build number and an HTTPS release feed URL.' >&2
    exit 1
fi
if [[ -n "$willy_weather_attribution" ]]; then
    for asset in WillyWeather.png BureauOfMeteorology.png; do
        if [[ ! -s "$willy_weather_attribution/$asset" ]] ||
           ! /usr/bin/sips -g format "$willy_weather_attribution/$asset" | grep -q 'format: png'; then
            printf 'WillyWeather attribution needs a valid %s in PULSEDECK_WILLYWEATHER_ATTRIBUTION_DIR.\n' "$asset" >&2
            exit 1
        fi
    done
fi
sign_options=(--force --options runtime --sign "$sign_identity")
if [[ -n "$weather_entitlements$weather_profile$bundle_id" ]]; then
    if [[ "$sign_identity" == "-" || ! -s "$weather_entitlements" || ! -s "$weather_profile" ||
          ! "$bundle_id" =~ ^[A-Za-z0-9][A-Za-z0-9.-]+$ ]]; then
        printf '%s\n' 'WeatherKit needs an Apple Development signing identity, entitlements, a profile and its bundle ID.' >&2
        exit 1
    fi
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.weatherkit' "$weather_entitlements")" != true ]]; then
        printf '%s\n' 'The WeatherKit entitlement must be enabled in the signing entitlements.' >&2
        exit 1
    fi
    profile_plist=$(security cms -D -i "$weather_profile")
    profile_bundle=$(plutil -extract 'Entitlements.com\.apple\.application-identifier' raw -o - - <<< "$profile_plist")
    profile_weather=$(plutil -extract 'Entitlements.com\.apple\.developer\.weatherkit' raw -o - - <<< "$profile_plist")
    if [[ "$profile_bundle" != *."$bundle_id" || "$profile_weather" != true ]]; then
        printf '%s\n' 'The provisioning profile must authorize WeatherKit for the supplied bundle ID.' >&2
        exit 1
    fi
    sign_options+=(--entitlements "$weather_entitlements")
fi
build_options=(-c release)
if [[ -n "${PULSEDECK_ARCH:-}" ]]; then build_options+=(--arch "$PULSEDECK_ARCH"); fi
if [[ "${PULSEDECK_EXPERIMENTAL_FAN_TARGET:-0}" == 1 ]]; then
    build_options+=(-Xswiftc -DPULSEDECK_EXPERIMENTAL_FAN_TARGET)
fi
if [[ -n "$sparkle_framework$sparkle_feed$sparkle_public_key" ]]; then
    if [[ "${sparkle_framework%/}" != */Sparkle.framework ||
          ! -f "$sparkle_framework/Versions/B/Sparkle" ||
          ! "$sparkle_feed" =~ ^https://[^/@:[:space:]]+(:[0-9]+)?/[^[:space:]]*$ ||
          ! "$sparkle_public_key" =~ ^[A-Za-z0-9+/]{43}=$ ||
          -n "$release_feed" ]]; then
        printf '%s\n' 'Sparkle needs Sparkle.framework, an HTTPS appcast URL and its Ed25519 public key. Omit the JSON release feed.' >&2
        exit 1
    fi
    codesign --verify --deep --strict "$sparkle_framework"
    if [[ "$sign_identity" == "-" ]]; then
        # A local ad hoc build has no Team ID for hardened library validation.
        sign_options=(--force --sign -)
    fi
    sparkle_framework=$(cd "$sparkle_framework" && pwd -P)
    framework_dir=$(dirname "$sparkle_framework")
    build_options+=(
        --scratch-path "${PULSEDECK_SPARKLE_BUILD_DIR:-$PWD/.build-sparkle}"
        -Xswiftc -DPULSEDECK_SPARKLE -Xswiftc -F -Xswiftc "$framework_dir"
        -Xlinker -F -Xlinker "$framework_dir" -Xlinker -framework -Xlinker Sparkle
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks
    )
fi
swift build "${build_options[@]}"
binary_dir=$(swift build "${build_options[@]}" --show-bin-path)
app="${PULSEDECK_DIST_DIR:-$PWD/dist}/PulseDeck.app"
mkdir -p "$app/Contents/MacOS"
install -m 755 "$binary_dir/PulseDeck" "$app/Contents/MacOS/PulseDeck"
mkdir -p "$app/Contents/Resources"
install -m 644 Resources/PulseDeck.icns "$app/Contents/Resources/PulseDeck.icns"
catalog="$app/Contents/Resources/CityDirectory"
mkdir -p "$catalog"
rsync -r --delete Sources/PulseDeck/CityDirectory/ "$catalog/"
country_directory="$app/Contents/Resources/IPCountry"
mkdir -p "$country_directory"
rsync -r --delete Sources/PulseDeck/IPCountry/ "$country_directory/"
mkdir -p "$app/Contents/Resources/WorldMap"
install -m 644 Sources/PulseDeck/WorldMap/Land.json "$app/Contents/Resources/WorldMap/"
localizations=(de fr ja zh-Hans zh-Hant)
for localization_dir in "$app/Contents/Resources/"*.lproj; do
    case "${localization_dir##*/}" in
        en.lproj|de.lproj|fr.lproj|ja.lproj|zh-Hans.lproj|zh-Hant.lproj) ;;
        *) rm -rf "$localization_dir" ;;
    esac
done
for localization in "${localizations[@]}"; do
    destination="$app/Contents/Resources/$localization.lproj"
    mkdir -p "$destination"
    rsync -r --delete "Resources/$localization.lproj/" "$destination/"
    plutil -lint "$destination/"*.strings
done
mkdir -p "$app/Contents/Resources/AccuWeather"
rsync -r --delete Resources/AccuWeather/ "$app/Contents/Resources/AccuWeather/"
willy_weather_resources="$app/Contents/Resources/WillyWeather"
if [[ -n "$willy_weather_attribution" ]]; then
    mkdir -p "$willy_weather_resources"
    install -m 644 "$willy_weather_attribution/WillyWeather.png" "$willy_weather_resources/"
    install -m 644 "$willy_weather_attribution/BureauOfMeteorology.png" "$willy_weather_resources/"
else
    rm -f "$willy_weather_resources/WillyWeather.png" "$willy_weather_resources/BureauOfMeteorology.png"
fi
daemon_dir="$app/Contents/Library/LaunchDaemons"
daemon="$daemon_dir/local.pulsedeck.monitor.fans.plist"
mkdir -p "$daemon_dir"
cat > "$daemon" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.pulsedeck.monitor.fans</string>
  <key>BundleProgram</key><string>Contents/MacOS/PulseDeck</string>
  <key>ProgramArguments</key><array><string>PulseDeck</string><string>--fan-service</string></array>
  <key>MachServices</key><dict><key>local.pulsedeck.monitor.fans</key><true/></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>Crashed</key><true/></dict>
</dict>
</plist>
PLIST
packet_daemon="$daemon_dir/local.pulsedeck.monitor.network-packets.plist"
cat > "$packet_daemon" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.pulsedeck.monitor.network-packets</string>
  <key>BundleProgram</key><string>Contents/MacOS/PulseDeck</string>
  <key>ProgramArguments</key><array><string>PulseDeck</string><string>--network-packet-service</string></array>
  <key>MachServices</key><dict><key>local.pulsedeck.monitor.network-packets</key><true/></dict>
</dict>
</plist>
PLIST
process_disk_daemon="$daemon_dir/local.pulsedeck.monitor.process-disk.plist"
cat > "$process_disk_daemon" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.pulsedeck.monitor.process-disk</string>
  <key>BundleProgram</key><string>Contents/MacOS/PulseDeck</string>
  <key>ProgramArguments</key><array><string>PulseDeck</string><string>--process-disk-service</string></array>
  <key>MachServices</key><dict><key>local.pulsedeck.monitor.process-disk</key><true/></dict>
</dict>
</plist>
PLIST
helper="$app/Contents/Helpers/PulseDeck Alerts.app"
mkdir -p "$helper/Contents/MacOS"
mkdir -p "$helper/Contents/Resources/AccuWeather"
install -m 644 Resources/AccuWeather/Logo.png "$helper/Contents/Resources/AccuWeather/"
if [[ -n "$willy_weather_attribution" ]]; then
    helper_weather_resources="$helper/Contents/Resources/WillyWeather"
    mkdir -p "$helper_weather_resources"
    install -m 644 "$willy_weather_resources/"{WillyWeather,BureauOfMeteorology}.png "$helper_weather_resources/"
else
    rm -rf "$helper/Contents/Resources/WillyWeather"
fi
install -m 755 "$binary_dir/PulseDeckAlerts" "$helper/Contents/MacOS/PulseDeckAlerts"
cat > "$helper/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>PulseDeckAlerts</string>
  <key>CFBundleIdentifier</key><string>local.pulsedeck.monitor.alerts</string>
  <key>CFBundleName</key><string>PulseDeck Alerts</string>
  <key>CFBundleDisplayName</key><string>PulseDeck Alerts</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.5</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>PulseDeck</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string></array>
  <key>CFBundleIdentifier</key><string>local.pulsedeck.monitor</string>
  <key>CFBundleIconFile</key><string>PulseDeck.icns</string>
  <key>CFBundleName</key><string>PulseDeck</string>
  <key>CFBundleDisplayName</key><string>PulseDeck</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.5</string>
  <key>LSUIElement</key><true/>
  <key>NSLocationUsageDescription</key><string>PulseDeck uses approximate location for local weather and sun and moon times. Location Services also allows PulseDeck to read your Wi-Fi network name when you enable that feature.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>PulseDeck uses approximate location for local weather and sun and moon times. Location Services also allows PulseDeck to read your Wi-Fi network name when you enable that feature.</string>
  <key>NSCalendarsUsageDescription</key><string>PulseDeck can show upcoming events next to world clocks.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>PulseDeck can show upcoming events next to world clocks.</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>local.pulsedeck.monitor.url</string>
      <key>CFBundleURLSchemes</key><array><string>pulsedeck</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST
for localization in "${localizations[@]}"; do
    plutil -insert CFBundleLocalizations -string "$localization" -append "$app/Contents/Info.plist"
done
for plist in "$app/Contents/Info.plist" "$helper/Contents/Info.plist"; do
    plutil -replace CFBundleShortVersionString -string "$release_version" "$plist"
    plutil -replace CFBundleVersion -string "$release_build" "$plist"
done
if [[ -n "$release_feed" ]]; then
    plutil -insert PulseDeckReleaseFeedURL -string "$release_feed" "$app/Contents/Info.plist"
fi
embedded_sparkle="$app/Contents/Frameworks/Sparkle.framework"
rm -rf "$embedded_sparkle"
if [[ -n "$sparkle_framework" ]]; then
    ditto "$sparkle_framework" "$embedded_sparkle"
    sparkle_version="$embedded_sparkle/Versions/B"
    for component in "$sparkle_version/Autoupdate" "$sparkle_version/Updater.app" "$sparkle_version/XPCServices/"*.xpc; do
        codesign --force --preserve-metadata=entitlements,flags --sign "$sign_identity" "$component"
    done
    codesign --force --sign "$sign_identity" "$sparkle_version"
    plutil -insert SUFeedURL -string "$sparkle_feed" "$app/Contents/Info.plist"
    plutil -insert SUPublicEDKey -string "$sparkle_public_key" "$app/Contents/Info.plist"
    plutil -insert SUEnableAutomaticChecks -bool false "$app/Contents/Info.plist"
    plutil -insert SUAutomaticallyUpdate -bool false "$app/Contents/Info.plist"
    plutil -insert SUVerifyUpdateBeforeExtraction -bool true "$app/Contents/Info.plist"
fi
if [[ -n "$bundle_id" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $bundle_id" "$app/Contents/Info.plist"
    install -m 644 "$weather_profile" "$app/Contents/embedded.provisionprofile"
else
    rm -f "$app/Contents/embedded.provisionprofile"
fi
plutil -lint "$app/Contents/Info.plist" "$helper/Contents/Info.plist" "$daemon" "$packet_daemon" "$process_disk_daemon"
codesign --force --options runtime --sign "$sign_identity" "$helper"
codesign "${sign_options[@]}" "$app"
codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
