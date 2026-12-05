import SwiftUI
import MapKit

struct StationSurroundingsView: View {
    let station: Station
    @State private var category = "Cafés"
    @State private var places: [MKMapItem] = []
    @State private var loading = false
    @State private var error: String?
    private let categories = ["Cafés", "Restaurants", "Hôtels", "Parkings"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Autour de la gare", selection: $category) {
                    ForEach(categories, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.segmented)
                if loading { ProgressView("Recherche autour de la gare…") }
                if let error { Text(error).foregroundStyle(.secondary) }
                Map(initialPosition: .region(.init(center: station.coordinate, latitudinalMeters: 1800, longitudinalMeters: 1800))) {
                    Marker(station.name, systemImage: "tram.fill", coordinate: station.coordinate).tint(.mint)
                    ForEach(Array(places.enumerated()), id: \.offset) { _, item in
                        Marker(item.name ?? category, coordinate: item.placemark.coordinate)
                    }
                }.frame(height: 260).clipShape(RoundedRectangle(cornerRadius: 18))
                Text("Lieux autour de \(station.name) · Apple Plans").font(.caption).foregroundStyle(.secondary)
                ForEach(Array(places.enumerated()), id: \.offset) { _, item in
                    Button { item.openInMaps() } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name ?? "Lieu")
                                if let subtitle = item.placemark.title { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }.padding(.vertical, 8)
                    }.buttonStyle(.plain)
                    Divider()
                }
                if !loading && error == nil && places.isEmpty { Text("Aucun lieu communiqué dans ce secteur.").foregroundStyle(.secondary) }
            }.padding()
        }.task(id: category) { await search() }
    }

    @MainActor private func search() async {
        places = []; error = nil; loading = true
        let request = MKLocalPointsOfInterestRequest(center: station.coordinate, radius: 1500)
        let poiCategory: MKPointOfInterestCategory = switch category {
        case "Restaurants": .restaurant
        case "Hôtels": .hotel
        case "Parkings": .parking
        default: .cafe
        }
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [poiCategory])
        let search = MKLocalSearch(request: request)
        do {
            let response = try await withTaskCancellationHandler {
                try await search.start()
            } onCancel: { search.cancel() }
            try Task.checkCancellation()
            let center = CLLocation(latitude: station.latitude, longitude: station.longitude)
            places = response.mapItems.filter { ($0.placemark.location?.distance(from: center) ?? .infinity) <= 3000 }
                .sorted { ($0.placemark.location?.distance(from: center) ?? .infinity) < ($1.placemark.location?.distance(from: center) ?? .infinity) }
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "La recherche autour de cette gare est momentanément indisponible."
            loading = false
        }
    }
}
