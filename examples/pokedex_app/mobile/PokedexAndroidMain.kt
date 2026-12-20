package dev.tsukuyomi.pokedex

import dev.tsukuyomi.bridge.HeadlessAndroidViewNode
import dev.tsukuyomi.bridge.TkyAndroidViewHost
import dev.tsukuyomi.bridge.TkyHostEvent
import dev.tsukuyomi.bridge.TkyLayoutFrame
import dev.tsukuyomi.bridge.TkyNative
import dev.tsukuyomi.bridge.TkySlabView
import dev.tsukuyomi.bridge.TkyViewNode
import dev.tsukuyomi.bridge.TkyViewNodeKind

object PokedexAndroidNative {
    @JvmStatic external fun nativeRunPokedex(mode: String): Array<Any>?
}

private class MiniJsonParser(private val s: String) {
    private var pos: Int = 0

    fun parse(): Any? {
        skipWs()
        val v = parseValue()
        skipWs()
        return v
    }

    private fun skipWs() {
        while (pos < s.length) {
            val c = s[pos]
            if (c == ' ' || c == '\n' || c == '\r' || c == '\t') pos += 1 else break
        }
    }

    private fun parseValue(): Any? {
        skipWs()
        if (pos >= s.length) return null
        return when (s[pos]) {
            '{' -> parseObject()
            '[' -> parseArray()
            '"' -> parseString()
            't' -> { pos += 4; true }
            'f' -> { pos += 5; false }
            'n' -> { pos += 4; null }
            else -> parseLong()
        }
    }

    private fun parseObject(): Map<String, Any?> {
        val out = LinkedHashMap<String, Any?>()
        pos += 1
        skipWs()
        if (pos < s.length && s[pos] == '}') {
            pos += 1
            return out
        }
        while (pos < s.length) {
            skipWs()
            val key = parseString()
            skipWs()
            pos += 1 // ':'
            val v = parseValue()
            out[key] = v
            skipWs()
            if (pos < s.length && s[pos] == ',') {
                pos += 1
            } else {
                pos += 1 // '}'
                break
            }
        }
        return out
    }

    private fun parseArray(): List<Any?> {
        val out = ArrayList<Any?>()
        pos += 1
        skipWs()
        if (pos < s.length && s[pos] == ']') {
            pos += 1
            return out
        }
        while (pos < s.length) {
            out.add(parseValue())
            skipWs()
            if (pos < s.length && s[pos] == ',') {
                pos += 1
            } else {
                pos += 1 // ']'
                break
            }
        }
        return out
    }

    private fun parseString(): String {
        val sb = StringBuilder()
        pos += 1
        while (pos < s.length) {
            val c = s[pos]
            if (c == '"') {
                pos += 1
                break
            } else if (c == '\\' && pos + 1 < s.length) {
                val esc = s[pos + 1]
                when (esc) {
                    '"' -> { sb.append('"'); pos += 2 }
                    '\\' -> { sb.append('\\'); pos += 2 }
                    '/' -> { sb.append('/'); pos += 2 }
                    'b' -> { sb.append('\b'); pos += 2 }
                    'f' -> { sb.append('\u000c'); pos += 2 }
                    'n' -> { sb.append('\n'); pos += 2 }
                    'r' -> { sb.append('\r'); pos += 2 }
                    't' -> { sb.append('\t'); pos += 2 }
                    'u' -> {
                        val hex = s.substring(pos + 2, pos + 6)
                        sb.append(hex.toInt(16).toChar())
                        pos += 6
                    }
                    else -> { sb.append(esc); pos += 2 }
                }
            } else {
                sb.append(c)
                pos += 1
            }
        }
        return sb.toString()
    }

    private fun parseLong(): Long {
        val start = pos
        if (pos < s.length && s[pos] == '-') pos += 1
        while (pos < s.length && s[pos] in '0'..'9') pos += 1
        return s.substring(start, pos).toLong()
    }
}

private data class RawAndroidNode(
    val id: Long,
    val parentId: Long,
    val kind: TkyViewNodeKind,
    val text: String,
    val desc: String,
    val frame: TkyLayoutFrame,
)

private fun buildAndroidTree(
    byId: Map<Long, RawAndroidNode>,
    kidsMap: Map<Long, List<Long>>,
    id: Long,
): TkyViewNode {
    val raw = byId[id]!!
    val children = (kidsMap[id] ?: emptyList()).map { buildAndroidTree(byId, kidsMap, it) }
    return TkyViewNode(
        id = raw.id,
        kind = raw.kind,
        frame = raw.frame,
        text = raw.text,
        children = children,
    )
}

private fun checkTrue(cond: Boolean, msg: String) {
    if (!cond) {
        throw AssertionError("ANDROID_FAIL: $msg")
    }
}

@Suppress("UNCHECKED_CAST")
fun main(args: Array<String>) {
    val mode = if (args.contains("--offline")) "offline" else "live"
    TkyNative.loadLibrary("tky_pokedex_android")

    val pair = PokedexAndroidNative.nativeRunPokedex(mode)
        ?: throw AssertionError("ANDROID_FAIL: nativeRunPokedex returned null")
    val jsonStr = pair[0] as String
    val slabHandle = pair[1] as Long

    val payload = MiniJsonParser(jsonStr).parse() as Map<String, Any?>
    checkTrue(payload["ok"] == true, "buildAndroidSnapshot failed: ${payload["error"]}")
    checkTrue((payload["webViewCount"] as Long) == 0L, "WebView usage detected")
    checkTrue((payload["layoutHandles"] as Long) == 0L, "Taffy layout handle leak detected")

    val rawNodes = payload["nodes"] as List<Map<String, Any?>>
    val byId = LinkedHashMap<Long, RawAndroidNode>()
    val kidsMap = LinkedHashMap<Long, MutableList<Long>>()
    val roots = ArrayList<Long>()
    val descToId = LinkedHashMap<String, Long>()

    for (m in rawNodes) {
        val id = m["id"] as Long
        val pid = m["parentId"] as Long
        val kind = when (m["kind"] as String) {
            "text" -> TkyViewNodeKind.Text
            "button" -> TkyViewNodeKind.Button
            "textInput" -> TkyViewNodeKind.TextInput
            else -> TkyViewNodeKind.Container
        }
        val text = m["text"] as String
        val desc = m["desc"] as String
        val x = (m["x"] as Long).toInt()
        val y = (m["y"] as Long).toInt()
        val w = (m["w"] as Long).toInt()
        val h = (m["h"] as Long).toInt()
        byId[id] = RawAndroidNode(id, pid, kind, text, desc, TkyLayoutFrame(id, x, y, w, h))
        if (desc.isNotEmpty()) {
            descToId[desc] = id
        }
        if (pid >= 0L) {
            kidsMap.getOrPut(pid) { ArrayList() }.add(id)
        } else {
            roots.add(id)
        }
    }

    val rootId = roots.first()
    val events = ArrayList<TkyHostEvent>()
    val host = TkyAndroidViewHost(onEvent = { events.add(it) })
    val tree = buildAndroidTree(byId, kidsMap, rootId)
    host.mount(tree)

    val updatedFrames: Int
    val slabWords: Int
    TkySlabView.fromOwnedHandle(slabHandle).use { frameSlab ->
        slabWords = frameSlab.length
        checkTrue(slabWords > 0 && slabWords % 5 == 0, "invalid frame slab length $slabWords")
        updatedFrames = host.applyLayoutFrames(frameSlab)
    }
    checkTrue(updatedFrames > 0, "expected updatedFrames > 0")

    val rootView = host.findViewById(rootId) as HeadlessAndroidViewNode
    checkTrue(rootView.right > rootView.left && rootView.bottom > rootView.top, "root bounds must be non-empty")

    val langId = descToId["lang-toggle"] ?: error("missing lang-toggle view")
    val searchId = descToId["search-input"] ?: error("missing search-input view")
    checkTrue(host.dispatchClick(langId), "dispatchClick failed")
    checkTrue(host.dispatchText(searchId, "pika"), "dispatchText failed")
    checkTrue(host.dispatchKey(searchId, 66, "ENTER"), "dispatchKey failed")
    checkTrue(events.size == 3, "expected 3 Android host events, got ${events.size}")

    host.teardown()
    checkTrue(host.rootView == null && rootView.isDetached, "views must detach on teardown")

    val pika = payload["pikachu"] as Map<String, Any?>
    val stats = pika["stats"] as Map<String, Any?>
    val live = TkyNative.nativeLiveAllocations()
    checkTrue(live == 0L, "memory leak detected: $live")

    println("=== Target 3a: Mobile Android (Kotlin/JNI TkyAndroidViewHost + Signed JAR) [$mode] ===")
    println("PokéAPI: fetched=${payload["fetchedCount"]} (total=${payload["apiTotalCount"]}), hydrated=${payload["hydratedEntriesCount"]}, httpCalls=${payload["httpCalls"]}")
    println("Pikachu: ${pika["dexNumber"]} ${pika["nameJa"]} (${pika["nameEn"]}) | ${pika["genusJa"]} | ${pika["height"]} / ${pika["weight"]}")
    println("Flavor(JA): ${pika["flavorJa"]}")
    println("Stats: HP=${stats["hp"]} ATK=${stats["attack"]} DEF=${stats["defense"]} SPA=${stats["spAtk"]} SPD=${stats["spDef"]} SPE=${stats["speed"]} TOTAL=${pika["total"]}")
    println("AndroidViewHost: density=300% nodes=${rawNodes.size} commands=${payload["commandCount"]} slabFrames=$updatedFrames ($slabWords words) rootBounds=(${rootView.left},${rootView.top},${rootView.right},${rootView.bottom}) events=${events.size} webViewCount=0 detached=true")
    println("KOTLIN_E2E_LIVE_ALLOCATIONS=$live")
}
