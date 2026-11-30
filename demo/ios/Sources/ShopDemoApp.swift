import SwiftUI
import os

@main
struct ShopDemoApp: App {
    @State private var shop = Shop()

    var body: some Scene {
        WindowGroup {
            ShopView().environment(shop)
        }
    }
}

/// Logs the way a real app does: a category per area, every level in use.
enum Log {
    static let app = Channel("ShopApp")
    static let http = Channel("Http")
    static let cart = Channel("Cart")
    static let checkout = Channel("Checkout")

    /// A logger whose lines all start with "[Shop]", so one search in Deckhand's log panel finds them among the system's.
    struct Channel {
        private let logger: Logger
        init(_ category: String) { logger = Logger(subsystem: "dev.deckhand.shopdemo", category: category) }
        func debug(_ m: String) { logger.debug("[Shop] \(m, privacy: .public)") }
        func info(_ m: String) { logger.info("[Shop] \(m, privacy: .public)") }
        func notice(_ m: String) { logger.notice("[Shop] \(m, privacy: .public)") }
        func warning(_ m: String) { logger.warning("[Shop] \(m, privacy: .public)") }
        func error(_ m: String) { logger.error("[Shop] \(m, privacy: .public)") }
        func fault(_ m: String) { logger.fault("[Shop] \(m, privacy: .public)") }
    }
}

struct Product: Identifiable, Decodable, Hashable {
    let id: Int
    let title: String
    let price: Double
    let category: String
    let thumbnail: URL
}

private struct ProductList: Decodable { let products: [Product] }

/// What the app does and what it says about it. Each action is one or two HTTP requests plus a few log lines.
@MainActor @Observable
final class Shop {
    var products: [Product] = []
    var cart: [Int: Int] = [:]
    var status = "Ready"
    var auto = false
    private var autoTask: Task<Void, Never>?

    var cartCount: Int { cart.values.reduce(0, +) }

    func load(limit: Int = 12, delay: Int = 0) async {
        status = "Loading"
        let query = delay > 0 ? "&delay=\(delay)" : ""
        guard let data = await get("https://dummyjson.com/products?limit=\(limit)&select=title,price,category,thumbnail\(query)").0,
              let list = try? JSONDecoder().decode(ProductList.self, from: data) else {
            status = "Could not load products"
            return
        }
        products = list.products
        Log.app.info("Loaded \(list.products.count) products")
        status = "Ready"
    }

    func add(_ product: Product) async {
        cart[product.id, default: 0] += 1
        Log.cart.debug("Added \(product.title), cart now \(self.cartCount) items")
        let body = #"{"userId":1,"products":[{"id":\#(product.id),"quantity":1}]}"#
        let (_, code) = await send("POST", "https://dummyjson.com/carts/add", body: body)
        if code == 201 { Log.cart.notice("Cart saved on the server") }
    }

    func applyCoupon() async {
        Log.cart.info("Checking coupon SPRING")
        let (_, code) = await get("https://dummyjson.com/products/9999")
        if code == 404 { Log.cart.warning("Coupon SPRING is not valid") }
    }

    func checkout() async {
        Log.checkout.info("Checkout started with \(self.cartCount) items")
        var attempt = 1
        while attempt <= 3 {
            let (_, code) = await send("PUT", attempt == 1 ? "https://httpbin.org/status/500" : "https://httpbin.org/anything/checkout", body: "{}")
            if code == 200 {
                Log.checkout.notice("Order accepted")
                cart = [:]
                return
            }
            Log.checkout.error("PUT /checkout failed: HTTP \(code)")
            if attempt < 3 { Log.checkout.error("Retrying in 1s (attempt \(attempt) of 3)") }
            try? await Task.sleep(for: .seconds(1))
            attempt += 1
        }
        Log.checkout.fault("Giving up on the order")
    }

    func slow() async {
        Log.app.info("Refreshing the full catalogue")
        await load(limit: 30, delay: 1800)
    }

    /// Keeps the log and the request list busy without anyone touching the screen. Launch with `-auto 1 -step N` to start it
    /// at launch, N steps into the loop, so several devices do not move in lockstep.
    func setAuto(_ on: Bool, startingAt first: Int = 0) {
        auto = on
        autoTask?.cancel()
        guard on else { return }
        autoTask = Task { [weak self] in
            var step = first
            while !Task.isCancelled {
                guard let self else { return }
                switch step % 5 {
                case 0: if let p = products.randomElement() { await add(p) }
                case 1: await applyCoupon()
                case 2: await checkout()
                case 3: await slow()
                default: await load()
                }
                step += 1
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    // MARK: HTTP

    @discardableResult
    private func get(_ url: String) async -> (Data?, Int) { await send("GET", url, body: nil) }

    private func send(_ method: String, _ url: String, body: String?) async -> (Data?, Int) {
        guard let u = URL(string: url) else { return (nil, 0) }
        var request = URLRequest(url: u)
        request.httpMethod = method
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("ShopDemo/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        Log.http.debug("--> \(method) \(u.path())")
        let start = Date()
        do {
            // a session per request: it reads the system proxy when it is made, so a capture that starts later still sees the traffic
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            Log.http.debug("<-- \(code) \(u.path()) (\(ms)ms, \(data.count)-byte body)")
            return (data, code)
        } catch {
            Log.http.error("<-- FAILED \(u.path()): \(error.localizedDescription)")
            return (nil, 0)
        }
    }
}
