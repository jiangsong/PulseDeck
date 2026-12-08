import Foundation

struct LunarPosition {
    let altitude: Double
    let eastwardComponent: Double
    let phase: Double
    let limbAngle: Double?
    let illuminatedFraction: Double

    static func at(_ date: Date, location: ForecastLocation) -> Self {
        let (days, longitude, latitude, distance, solarLongitude) = ecliptic(at: date)
        let phase = normalize(longitude - solarLongitude) / 360
        let obliquity = 23.4393 - 0.0000003563 * days
        let x = distance * cosine(latitude) * cosine(longitude)
        let y = distance * cosine(latitude) * sine(longitude)
        let z = distance * sine(latitude)
        let equatorialY = y * cosine(obliquity) - z * sine(obliquity)
        let equatorialZ = y * sine(obliquity) + z * cosine(obliquity)

        // Subtract the sea-level observer's vector before projecting onto local up.
        let sidereal = normalize(280.46061837 + 360.98564736629 * (days - 1.5) + location.longitude)
        let sinLatitude = sine(location.latitude)
        let cosLatitude = cosine(location.latitude)
        let eccentricitySquared = 0.00669438
        let radius = 1 / sqrt(1 - eccentricitySquared * sinLatitude * sinLatitude)
        let sinSidereal = sine(sidereal)
        let cosSidereal = cosine(sidereal)
        let upX = cosLatitude * cosSidereal
        let upY = cosLatitude * sinSidereal
        let localX = x - radius * upX
        let localY = equatorialY - radius * upY
        let localZ = equatorialZ - radius * (1 - eccentricitySquared) * sinLatitude
        let radial = localX * cosSidereal + localY * sinSidereal
        let vertical = radial * cosLatitude + localZ * sinLatitude
        let east = -localX * sinSidereal + localY * cosSidereal
        let north = -radial * sinLatitude + localZ * cosLatitude
        let altitude = atan2(vertical, hypot(east, north)) / radians

        let sunX = cosine(solarLongitude)
        let sunY = sine(solarLongitude) * cosine(obliquity)
        let sunZ = sine(solarLongitude) * sine(obliquity)
        let sunRadial = sunX * cosSidereal + sunY * sinSidereal
        let sunEast = -sunX * sinSidereal + sunY * cosSidereal
        let sunNorth = -sunRadial * sinLatitude + sunZ * cosLatitude
        let sunUp = sunRadial * cosLatitude + sunZ * sinLatitude
        let horizontal = hypot(east, north)
        let range = hypot(horizontal, vertical)
        let separation = (east * sunEast + north * sunNorth + vertical * sunUp) / range
        let illuminatedFraction = (1 - min(1, max(-1, separation))) / 2

        // Project the Sun onto the Moon's sky-plane axes, clockwise from local up.
        // The vertical axis is undefined directly above or below the observer.
        let right = sunEast * north - sunNorth * east
        let up = sunUp * horizontal * horizontal - (sunEast * east + sunNorth * north) * vertical
        let limbAngle = horizontal > 1e-6 && hypot(right, up / range) > 1e-6
            ? atan2(right, up / range) : nil
        return Self(altitude: altitude, eastwardComponent: east, phase: phase,
                    limbAngle: limbAngle, illuminatedFraction: illuminatedFraction)
    }

    static func phase(at date: Date) -> Double {
        let (_, longitude, _, _, solarLongitude) = ecliptic(at: date)
        return normalize(longitude - solarLongitude) / 360
    }

    // Schlyter's low-precision lunar elements and perturbations, of date.
    private static func ecliptic(at date: Date) -> (days: Double, longitude: Double, latitude: Double,
                                                     distance: Double, solarLongitude: Double) {
        let days = (date.timeIntervalSince1970 - 946_598_400) / 86_400
        let node = 125.1228 - 0.0529538083 * days
        let inclination = 5.1454
        let perigee = 318.0634 + 0.1643573223 * days
        let lunarAnomaly = normalize(115.3654 + 13.0649929509 * days)
        let solarAnomaly = normalize(356.0470 + 0.9856002585 * days)
        let solarPerihelion = 282.9404 + 0.0000470935 * days
        let lunarMeanLongitude = lunarAnomaly + perigee + node
        let elongation = lunarMeanLongitude - solarAnomaly - solarPerihelion
        let latitudeArgument = lunarMeanLongitude - node
        let doubleElongation = 2 * elongation
        let evection = lunarAnomaly - doubleElongation

        let lunarOrbit = orbit(anomaly: lunarAnomaly, eccentricity: 0.0549)
        var distance = 60.2666 * lunarOrbit.radius
        let angle = lunarOrbit.angle + perigee
        let eclipticLongitude = node + atan2(cosine(inclination) * sine(angle), cosine(angle)) / radians
        let eclipticLatitude = asin(sine(inclination) * sine(angle)) / radians
        let longitude = eclipticLongitude
            - 1.274 * sine(evection) + 0.658 * sine(doubleElongation) - 0.186 * sine(solarAnomaly)
            - 0.059 * sine(2 * lunarAnomaly - doubleElongation) - 0.057 * sine(evection + solarAnomaly)
            + 0.053 * sine(lunarAnomaly + doubleElongation) + 0.046 * sine(doubleElongation - solarAnomaly)
            + 0.041 * sine(lunarAnomaly - solarAnomaly) - 0.035 * sine(elongation)
            - 0.031 * sine(lunarAnomaly + solarAnomaly) - 0.015 * sine(2 * latitudeArgument - doubleElongation)
            + 0.011 * sine(lunarAnomaly - 2 * doubleElongation)
        let latitude = eclipticLatitude
            - 0.173 * sine(latitudeArgument - doubleElongation) - 0.055 * sine(evection - latitudeArgument)
            - 0.046 * sine(evection + latitudeArgument) + 0.033 * sine(latitudeArgument + doubleElongation)
            + 0.017 * sine(2 * lunarAnomaly + latitudeArgument)
        distance -= 0.58 * cosine(evection) + 0.46 * cosine(doubleElongation)

        let solarOrbit = orbit(anomaly: solarAnomaly, eccentricity: 0.016709 - 0.000000001151 * days)
        return (days, longitude, latitude, distance, solarOrbit.angle + solarPerihelion)
    }

    private static let radians = Double.pi / 180

    private static func normalize(_ degrees: Double) -> Double {
        let remainder = degrees.truncatingRemainder(dividingBy: 360)
        return remainder < 0 ? remainder + 360 : remainder
    }

    private static func sine(_ degrees: Double) -> Double { sin(degrees * radians) }
    private static func cosine(_ degrees: Double) -> Double { cos(degrees * radians) }

    private static func orbit(anomaly: Double, eccentricity: Double) -> (angle: Double, radius: Double) {
        let mean = anomaly * radians
        var eccentric = mean
        for _ in 0..<3 {
            eccentric -= (eccentric - eccentricity * sin(eccentric) - mean) / (1 - eccentricity * cos(eccentric))
        }
        let x = cos(eccentric) - eccentricity
        let y = sqrt(1 - eccentricity * eccentricity) * sin(eccentric)
        return (atan2(y, x) / radians, hypot(x, y))
    }
}

struct LunarDay {
    // The Moon's mean apparent radius (16′) plus standard horizon refraction (34′).
    private static let horizon = -50.0 / 60

    let samples: [AltitudeTrack.Sample]
    let moonrise: [Date]
    let moonset: [Date]
    let transits: [AltitudeTrack.Sample]
    let moonlightDuration: TimeInterval
    let phase: Double

    static func crossings(in day: DateInterval, location: ForecastLocation) -> [(date: Date, rising: Bool)] {
        AltitudeTrack(day: day) { LunarPosition.at($0, location: location).altitude }.crossings(at: horizon)
    }

    init(day: DateInterval, location: ForecastLocation) {
        func position(_ date: Date) -> LunarPosition { LunarPosition.at(date, location: location) }
        func altitude(_ date: Date) -> Double { position(date).altitude }
        let track = AltitudeTrack(day: day, altitude: altitude)
        samples = track.samples
        let crossings = track.crossings(at: Self.horizon)
        moonrise = crossings.filter(\.rising).map(\.date)
        moonset = crossings.filter { !$0.rising }.map(\.date)
        // At upper transit the Moon moves from east to west across the local meridian.
        let eastTrack = AltitudeTrack(day: day) { position($0).eastwardComponent }
        transits = eastTrack.crossings(at: 0).compactMap { crossing in
            guard !crossing.rising, crossing.date < day.end else { return nil }
            return AltitudeTrack.Sample(date: crossing.date, altitude: altitude(crossing.date))
        }
        moonlightDuration = AltitudeTrack.duration(in: day, crossings: crossings,
                                                   startsAbove: altitude(day.start) >= Self.horizon)
        phase = LunarPosition.phase(at: day.start.addingTimeInterval(day.duration / 2))
    }
}
