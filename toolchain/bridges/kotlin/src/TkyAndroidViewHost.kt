package dev.tsukuyomi.bridge

data class TkyLayoutFrame(
    val nodeId: Long,
    val x: Int,
    val y: Int,
    val width: Int,
    val height: Int,
) {
    val left: Int get() = x
    val top: Int get() = y
    val right: Int get() = x + width
    val bottom: Int get() = y + height
}

enum class TkyViewNodeKind {
    Container,
    Text,
    Button,
    TextInput,
}

data class TkyViewNode(
    val id: Long,
    val kind: TkyViewNodeKind,
    val frame: TkyLayoutFrame,
    val text: String = "",
    val children: List<TkyViewNode> = emptyList(),
)

sealed class TkyHostEvent {
    data class Click(val nodeId: Long) : TkyHostEvent()
    data class TextChanged(val nodeId: Long, val text: String) : TkyHostEvent()
    data class KeyDown(val nodeId: Long, val keyCode: Int, val keyLabel: String = "") : TkyHostEvent()
}

interface TkyPlatformView {
    val nodeId: Long
    val kind: TkyViewNodeKind
    val left: Int
    val top: Int
    val right: Int
    val bottom: Int
    var text: String

    fun layout(left: Int, top: Int, right: Int, bottom: Int)
    fun setOnClickListener(listener: ((Long) -> Unit)?)
    fun setOnTextChangedListener(listener: ((Long, String) -> Unit)?)
    fun setOnKeyDownListener(listener: ((Long, Int, String) -> Unit)?)
    fun performClick(): Boolean
    fun performTextChange(newText: String): Boolean
    fun performKeyDown(keyCode: Int, keyLabel: String = ""): Boolean
    fun addChild(child: TkyPlatformView)
    fun removeAllChildren()
    fun detach()
}

interface TkyPlatformViewFactory {
    fun createView(node: TkyViewNode): TkyPlatformView
}

class HeadlessAndroidViewNode(
    override val nodeId: Long,
    override val kind: TkyViewNodeKind,
    initialText: String = "",
) : TkyPlatformView {
    override var left: Int = 0
        private set
    override var top: Int = 0
        private set
    override var right: Int = 0
        private set
    override var bottom: Int = 0
        private set
    override var text: String = initialText

    private val childList: MutableList<TkyPlatformView> = mutableListOf()
    private var clickListener: ((Long) -> Unit)? = null
    private var textChangedListener: ((Long, String) -> Unit)? = null
    private var keyDownListener: ((Long, Int, String) -> Unit)? = null

    var isDetached: Boolean = false
        private set

    val children: List<TkyPlatformView>
        get() = childList.toList()

    val width: Int
        get() = right - left

    val height: Int
        get() = bottom - top

    override fun layout(left: Int, top: Int, right: Int, bottom: Int) {
        this.left = left
        this.top = top
        this.right = right
        this.bottom = bottom
    }

    override fun setOnClickListener(listener: ((Long) -> Unit)?) {
        clickListener = listener
    }

    override fun setOnTextChangedListener(listener: ((Long, String) -> Unit)?) {
        textChangedListener = listener
    }

    override fun setOnKeyDownListener(listener: ((Long, Int, String) -> Unit)?) {
        keyDownListener = listener
    }

    override fun performClick(): Boolean {
        val listener = clickListener ?: return false
        if (isDetached) {
            return false
        }
        listener(nodeId)
        return true
    }

    override fun performTextChange(newText: String): Boolean {
        if (isDetached) {
            return false
        }
        text = newText
        val listener = textChangedListener ?: return false
        listener(nodeId, newText)
        return true
    }

    override fun performKeyDown(keyCode: Int, keyLabel: String): Boolean {
        val listener = keyDownListener ?: return false
        if (isDetached) {
            return false
        }
        listener(nodeId, keyCode, keyLabel)
        return true
    }

    override fun addChild(child: TkyPlatformView) {
        childList.add(child)
    }

    override fun removeAllChildren() {
        childList.clear()
    }

    override fun detach() {
        clickListener = null
        textChangedListener = null
        keyDownListener = null
        childList.clear()
        isDetached = true
    }
}

object HeadlessAndroidViewFactory : TkyPlatformViewFactory {
    override fun createView(node: TkyViewNode): TkyPlatformView {
        return HeadlessAndroidViewNode(
            nodeId = node.id,
            kind = node.kind,
            initialText = node.text,
        )
    }
}

// The renderer only depends on the platform interface. The compatibility
// constructor below keeps existing JVM callers on the headless factory.
class TkyAndroidViewHost(
    private val factory: TkyPlatformViewFactory,
    var onEvent: ((TkyHostEvent) -> Unit)? = null,
) {
    constructor(onEvent: ((TkyHostEvent) -> Unit)? = null) :
        this(HeadlessAndroidViewFactory, onEvent)

    private val viewsById: MutableMap<Long, TkyPlatformView> = LinkedHashMap()

    var rootView: TkyPlatformView? = null
        private set

    fun mount(root: TkyViewNode): TkyPlatformView {
        teardown()
        val built = buildTree(root)
        rootView = built
        return built
    }

    private fun buildTree(node: TkyViewNode): TkyPlatformView {
        val view = factory.createView(node)
        view.text = node.text
        view.layout(node.frame.left, node.frame.top, node.frame.right, node.frame.bottom)
        view.setOnClickListener { id ->
            if (viewsById[id] === view) onEvent?.invoke(TkyHostEvent.Click(id))
        }
        view.setOnTextChangedListener { id, newText ->
            if (viewsById[id] === view) onEvent?.invoke(TkyHostEvent.TextChanged(id, newText))
        }
        view.setOnKeyDownListener { id, keyCode, keyLabel ->
            if (viewsById[id] === view) onEvent?.invoke(TkyHostEvent.KeyDown(id, keyCode, keyLabel))
        }
        viewsById[node.id] = view
        for (childNode in node.children) {
            val childView = buildTree(childNode)
            view.addChild(childView)
        }
        return view
    }

    fun updateFrames(frames: List<TkyLayoutFrame>): Int {
        var updated = 0
        for (frame in frames) {
            val view = viewsById[frame.nodeId] ?: continue
            view.layout(frame.left, frame.top, frame.right, frame.bottom)
            updated += 1
        }
        return updated
    }

    /**
     * Zero-copy application of packed 5-long IBSL v1 layout frame records:
     * `[nodeId, x, y, width, height]`.
     */
    fun applyLayoutFrames(slab: TkySlabView): Int {
        require(slab.length % FRAME_RECORD_STRIDE == 0) {
            "IBSL v1 layout slab length (${slab.length}) must be a multiple of $FRAME_RECORD_STRIDE"
        }
        return slab.withLongBuffer { buf ->
            var updated = 0
            var offset = 0
            while (offset < slab.length) {
                val nodeId = buf.get(offset)
                val x = buf.get(offset + 1).toInt()
                val y = buf.get(offset + 2).toInt()
                val w = buf.get(offset + 3).toInt()
                val h = buf.get(offset + 4).toInt()
                val view = viewsById[nodeId]
                if (view != null) {
                    view.layout(x, y, x + w, y + h)
                    updated += 1
                }
                offset += FRAME_RECORD_STRIDE
            }
            updated
        }
    }

    fun findViewById(nodeId: Long): TkyPlatformView? {
        return viewsById[nodeId]
    }

    fun dispatchClick(nodeId: Long): Boolean {
        val view = viewsById[nodeId] ?: return false
        return view.performClick()
    }

    fun dispatchText(nodeId: Long, text: String): Boolean {
        val view = viewsById[nodeId] ?: return false
        return view.performTextChange(text)
    }

    fun dispatchKey(nodeId: Long, keyCode: Int, keyLabel: String = ""): Boolean {
        val view = viewsById[nodeId] ?: return false
        return view.performKeyDown(keyCode, keyLabel)
    }

    fun teardown() {
        val allViews = viewsById.values.toList().asReversed()
        viewsById.clear()
        rootView = null
        for (view in allViews) {
            view.removeAllChildren()
            view.detach()
        }
    }

    companion object {
        const val FRAME_RECORD_STRIDE: Int = 5
    }
}
