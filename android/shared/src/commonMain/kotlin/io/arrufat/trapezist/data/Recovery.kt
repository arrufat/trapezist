package io.arrufat.trapezist.data

import kotlinx.serialization.Serializable

/**
 * A document's unsaved changes, kept in its copy by a checkpoint as the app went out of sight,
 * for a process stopped meanwhile to open again with them. [uri] is its place, [path] its copy.
 */
@Serializable
data class Recovery(
    val uri: String,
    val path: String,
    val name: String,
    val size: Long? = null,
    val modified: Long? = null,
)
