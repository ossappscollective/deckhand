package dev.deckhand.shopdemo

import android.app.Activity
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

/** One screen: a product list, an action bar, and an Auto switch that keeps the log and the request list busy. */
class MainActivity : Activity() {
    private val io = Executors.newFixedThreadPool(4)
    private val main = Handler(Looper.getMainLooper())
    private val images = HashMap<String, Bitmap>()
    private val cart = HashMap<Int, Int>()
    private lateinit var list: LinearLayout
    private lateinit var checkoutButton: Button
    @Volatile private var auto = false
    private var products = emptyList<Product>()

    private class Product(val id: Int, val title: String, val price: Double, val category: String, val thumbnail: String)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Log.i("ShopApp", "[Shop] ShopDemo started")
        setContentView(build())
        load()
        if (intent.getBooleanExtra("auto", false)) setAuto(true, intent.getIntExtra("step", 0))
    }

    // region UI

    private fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()
    private fun color(id: Int) = getColor(id)

    private fun rounded(fill: Int, radius: Int) = GradientDrawable().apply { setColor(fill); cornerRadius = dp(radius).toFloat() }

    private fun text(s: String, sp: Float, c: Int, bold: Boolean = false) = TextView(this).apply {
        text = s; setTextSize(TypedValue.COMPLEX_UNIT_SP, sp); setTextColor(c)
        if (bold) typeface = Typeface.DEFAULT_BOLD
    }

    private fun pill(label: String, filled: Boolean, onClick: () -> Unit) = Button(this).apply {
        text = label; isAllCaps = false; setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f); stateListAnimator = null
        setTextColor(if (filled) 0xFFFFFFFF.toInt() else color(R.color.accent))
        background = rounded(if (filled) color(R.color.accent) else color(R.color.card), 22)
        setPadding(dp(14), 0, dp(14), 0); minHeight = 0; minimumHeight = dp(44)
        setOnClickListener { onClick() }
    }

    private fun build(): View {
        val root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(color(R.color.bg)) }
        root.setOnApplyWindowInsetsListener { v, insets ->
            v.setPadding(0, insets.systemWindowInsetTop, 0, insets.systemWindowInsetBottom); insets
        }

        val header = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL; setPadding(dp(20), dp(12), dp(20), dp(8))
            addView(text("Shop", 34f, color(R.color.text), bold = true), LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(text("Auto", 15f, color(R.color.text2)).apply { setPadding(0, 0, dp(8), 0) })
            addView(Switch(this@MainActivity).apply { isChecked = intent.getBooleanExtra("auto", false); setOnCheckedChangeListener { _, on -> setAuto(on) } })
        }
        list = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(16), dp(4), dp(16), dp(12)) }
        val scroll = ScrollView(this).apply { addView(list) }

        checkoutButton = pill("Checkout (0)", filled = true) { run { checkout() } }
        val bar = LinearLayout(this).apply {
            setBackgroundColor(color(R.color.bar)); setPadding(dp(16), dp(10), dp(16), dp(10)); gravity = Gravity.CENTER_VERTICAL
            addView(pill("Coupon", false) { run { applyCoupon() } }, LinearLayout.LayoutParams(0, dp(44), 1f).apply { marginEnd = dp(8) })
            addView(pill("Refresh", false) { run { slow() } }, LinearLayout.LayoutParams(0, dp(44), 1f).apply { marginEnd = dp(8) })
            addView(checkoutButton, LinearLayout.LayoutParams(0, dp(44), 1.4f))
        }
        root.addView(header)
        root.addView(scroll, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        root.addView(bar)
        return root
    }

    private fun row(p: Product): View = LinearLayout(this).apply {
        gravity = Gravity.CENTER_VERTICAL; setPadding(dp(10), dp(10), dp(10), dp(10))
        background = rounded(color(R.color.card), 16)
        val image = ImageView(this@MainActivity).apply { scaleType = ImageView.ScaleType.CENTER_CROP; clipToOutline = true; background = rounded(color(R.color.bg), 12) }
        addView(image, LinearLayout.LayoutParams(dp(56), dp(56)))
        val names = LinearLayout(this@MainActivity).apply {
            orientation = LinearLayout.VERTICAL; setPadding(dp(12), 0, dp(8), 0)
            addView(text(p.title, 15f, color(R.color.text), bold = true).apply { maxLines = 1; ellipsize = android.text.TextUtils.TruncateAt.END })
            addView(text(p.category.replaceFirstChar { it.uppercase() }, 12f, color(R.color.text2)))
        }
        addView(names, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        addView(text("$%.2f".format(p.price), 15f, color(R.color.text)).apply { setPadding(0, 0, dp(10), 0) })
        addView(Button(this@MainActivity).apply {
            text = "+"; setTextColor(0xFFFFFFFF.toInt()); setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f); stateListAnimator = null
            background = rounded(color(R.color.accent), 15); setPadding(0, 0, 0, 0); minHeight = 0; minimumHeight = 0; minWidth = 0; minimumWidth = 0
            setOnClickListener { run { add(p) } }
        }, LinearLayout.LayoutParams(dp(30), dp(30)))
        val lp = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(10) }
        layoutParams = lp
        loadImage(p.thumbnail, image)
    }

    private fun showProducts() {
        list.removeAllViews()
        products.forEach { list.addView(row(it)) }
    }

    private fun updateCart() { checkoutButton.text = "Checkout (${cart.values.sum()})" }

    // endregion

    // region Actions: each is one or two requests and a few log lines

    private fun run(block: () -> Unit) { io.execute(block) }

    private fun load(limit: Int = 12, delay: Int = 0) {
        val q = if (delay > 0) "&delay=$delay" else ""
        io.execute {
            val (body, _) = send("GET", "https://dummyjson.com/products?limit=$limit&select=title,price,category,thumbnail$q")
            body ?: return@execute
            val array = JSONObject(body).getJSONArray("products")
            products = (0 until array.length()).map {
                val o = array.getJSONObject(it)
                Product(o.getInt("id"), o.getString("title"), o.getDouble("price"), o.getString("category"), o.getString("thumbnail"))
            }
            Log.i("ShopApp", "[Shop] Loaded ${products.size} products")
            main.post { showProducts() }
        }
    }

    private fun add(p: Product) {
        cart[p.id] = (cart[p.id] ?: 0) + 1
        main.post { updateCart() }
        Log.d("Cart", "[Shop] Added ${p.title}, cart now ${cart.values.sum()} items")
        val (_, code) = send("POST", "https://dummyjson.com/carts/add", """{"userId":1,"products":[{"id":${p.id},"quantity":1}]}""")
        if (code == 201) Log.i("Cart", "[Shop] Cart saved on the server")
    }

    private fun applyCoupon() {
        Log.i("Cart", "[Shop] Checking coupon SPRING")
        val (_, code) = send("GET", "https://dummyjson.com/products/9999")
        if (code == 404) Log.w("Cart", "[Shop] Coupon SPRING is not valid")
    }

    private fun checkout() {
        Log.i("Checkout", "[Shop] Checkout started with ${cart.values.sum()} items")
        for (attempt in 1..3) {
            val (_, code) = send("PUT", if (attempt == 1) "https://httpbin.org/status/500" else "https://httpbin.org/anything/checkout", "{}")
            if (code == 200) {
                Log.i("Checkout", "[Shop] Order accepted")
                cart.clear(); main.post { updateCart() }
                return
            }
            Log.e("Checkout", "[Shop] PUT /checkout failed: HTTP $code")
            if (attempt < 3) Log.e("Checkout", "[Shop] Retrying in 1s (attempt $attempt of 3)")
            Thread.sleep(1000)
        }
        Log.wtf("Checkout", "[Shop] Giving up on the order")
    }

    private fun slow() {
        Log.i("ShopApp", "[Shop] Refreshing the full catalogue")
        load(limit = 30, delay = 1800)
    }

    /** Started at launch with `--ez auto true --ei step N`, N steps into the loop, so several devices do not move in lockstep. */
    private fun setAuto(on: Boolean, first: Int = 0) {
        auto = on
        if (!on) return
        io.execute {
            var step = first
            while (auto) {
                when (step % 5) {
                    0 -> products.randomOrNull()?.let { add(it) }
                    1 -> applyCoupon()
                    2 -> checkout()
                    3 -> slow()
                    else -> load()
                }
                step++
                Thread.sleep(3000)
            }
        }
    }

    // endregion

    // region HTTP

    private fun send(method: String, url: String, body: String? = null): Pair<String?, Int> {
        val path = URL(url).path
        Log.d("Http", "[Shop] --> $method $path")
        val start = System.currentTimeMillis()
        return try {
            val c = URL(url).openConnection() as HttpURLConnection
            c.requestMethod = method
            c.connectTimeout = 15000; c.readTimeout = 20000
            c.setRequestProperty("User-Agent", "ShopDemo/1.0 (Android)")
            if (body != null) {
                c.doOutput = true
                c.setRequestProperty("Content-Type", "application/json")
                c.outputStream.use { it.write(body.toByteArray()) }
            }
            val code = c.responseCode
            val text = (if (code < 400) c.inputStream else c.errorStream)?.use { it.readBytes() }
            Log.d("Http", "[Shop] <-- $code $path (${System.currentTimeMillis() - start}ms, ${text?.size ?: 0}-byte body)")
            Pair(text?.toString(Charsets.UTF_8), code)
        } catch (e: Exception) {
            Log.e("Http", "[Shop] <-- FAILED $path: ${e.message}")
            Pair(null, 0)
        }
    }

    private fun loadImage(url: String, view: ImageView) {
        images[url]?.let { view.setImageBitmap(it); return }
        io.execute {
            try {
                val c = URL(url).openConnection() as HttpURLConnection
                val bitmap = c.inputStream.use { BitmapFactory.decodeStream(it) } ?: return@execute
                images[url] = bitmap
                main.post { view.setImageBitmap(bitmap) }
            } catch (e: Exception) {
                Log.w("Http", "[Shop] image $url: ${e.message}")
            }
        }
    }

    // endregion

    override fun onDestroy() { auto = false; super.onDestroy() }
}
