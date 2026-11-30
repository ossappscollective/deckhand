import SwiftUI

struct ShopView: View {
    @Environment(Shop.self) private var shop

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(shop.products) { product in
                        ProductRow(product: product)
                    }
                    if shop.products.isEmpty {
                        ProgressView().padding(.top, 80)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .navigationTitle("Shop")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Toggle("Auto", isOn: Binding(get: { shop.auto }, set: { shop.setAuto($0) }))
                        .toggleStyle(.button)
                }
            }
            .safeAreaInset(edge: .bottom) { ActionBar() }
        }
        .task {
            Log.app.info("ShopDemo started")
            await shop.load()
            if UserDefaults.standard.bool(forKey: "auto") { shop.setAuto(true, startingAt: UserDefaults.standard.integer(forKey: "step")) }
        }
    }
}

private struct ProductRow: View {
    @Environment(Shop.self) private var shop
    let product: Product

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: product.thumbnail) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.secondary.opacity(0.15)
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 2) {
                Text(product.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(product.category.capitalized).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Text("$" + String(format: "%.2f", product.price)).font(.subheadline.monospacedDigit())
            Button {
                Task { await shop.add(product) }
            } label: {
                Image(systemName: "plus").font(.footnote.weight(.bold)).frame(width: 30, height: 30)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Circle())
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ActionBar: View {
    @Environment(Shop.self) private var shop

    var body: some View {
        HStack(spacing: 8) {
            bar("Coupon", "tag") { await shop.applyCoupon() }
            bar("Refresh", "arrow.clockwise") { await shop.slow() }
            Button { Task { await shop.checkout() } } label: {
                Label("Checkout (\(shop.cartCount))", systemImage: "cart").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
        .controlSize(.regular)
        .font(.subheadline)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }

    private func bar(_ title: String, _ icon: String, _ action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: { Label(title, systemImage: icon) }
            .buttonStyle(.bordered)
    }
}
