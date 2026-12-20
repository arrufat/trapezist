package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource

/** A line describing a signature: its string and that string's arguments */
data class SignatureLine(val text: StringResource, val args: List<String> = emptyList())

/**
 * The lines describing a signature, worded as GTK's: whether it holds, when, its timestamp,
 * what its issuers said of revocation, why, where, and whether the file changed since.
 * [formatDate] formats Unix seconds.
 */
fun SignatureInfo.lines(formatDate: (Long) -> String): List<SignatureLine> = buildList {
    verdictLine(formatDate)?.let(::add)
    if (date > 0L) add(SignatureLine(Res.string.sig_signed_on, listOf(formatDate(date))))
    when (timestamp) {
        SignatureInfo.TIMESTAMP_UNTRUSTED -> add(SignatureLine(Res.string.sig_timestamp_untrusted))
        SignatureInfo.TIMESTAMP_HOLDS -> add(
            when {
                timestampTime <= 0L -> SignatureLine(Res.string.sig_timestamped_bare)
                timestampServer.isNotEmpty() -> SignatureLine(Res.string.sig_timestamped_by, listOf(formatDate(timestampTime), timestampServer))
                else -> SignatureLine(Res.string.sig_timestamped, listOf(formatDate(timestampTime)))
            },
        )
    }
    when (revocation) {
        SignatureInfo.REVOCATION_REVOKED_AFTER -> add(
            if (revokedAt > 0L) SignatureLine(Res.string.sig_revoked_after_on, listOf(formatDate(revokedAt)))
            else SignatureLine(Res.string.sig_revoked_after),
        )
        SignatureInfo.REVOCATION_STORED -> add(SignatureLine(Res.string.sig_not_revoked_stored))
        SignatureInfo.REVOCATION_GOOD -> add(SignatureLine(Res.string.sig_not_revoked))
        SignatureInfo.REVOCATION_UNKNOWN -> add(SignatureLine(Res.string.sig_revocation_unknown))
        SignatureInfo.REVOCATION_UNCHECKED -> add(SignatureLine(Res.string.sig_revocation_unchecked))
    }
    if (reason.isNotBlank()) add(SignatureLine(Res.string.sig_reason, listOf(reason)))
    if (location.isNotBlank()) add(SignatureLine(Res.string.sig_location, listOf(location)))
    when (changed) {
        SignatureInfo.CHANGE_CHANGED -> add(SignatureLine(Res.string.sig_changed_after))
        SignatureInfo.CHANGE_UNCHANGED -> add(SignatureLine(Res.string.sig_unchanged_since))
    }
}

/** Whether it holds, and how far its certificate is trusted; null if unchecked */
private fun SignatureInfo.verdictLine(formatDate: (Long) -> String): SignatureLine? = when (verdict) {
    SignatureInfo.BROKEN -> SignatureLine(Res.string.sig_verdict_broken)
    SignatureInfo.REVOKED ->
        if (revokedAt > 0L) SignatureLine(Res.string.sig_verdict_revoked_on, listOf(formatDate(revokedAt)))
        else SignatureLine(Res.string.sig_verdict_revoked)
    SignatureInfo.TRUSTED -> SignatureLine(Res.string.sig_verdict_trusted, listOf(issuer))
    SignatureInfo.UNTRUSTED -> SignatureLine(Res.string.sig_verdict_untrusted, listOf(issuer))
    SignatureInfo.SELF_SIGNED -> SignatureLine(Res.string.sig_verdict_self_signed)
    SignatureInfo.EXPIRED -> SignatureLine(Res.string.sig_verdict_expired)
    SignatureInfo.NOT_YET_VALID -> SignatureLine(Res.string.sig_verdict_not_yet_valid)
    SignatureInfo.INVALID_CHAIN -> SignatureLine(Res.string.sig_verdict_invalid_chain)
    else -> null
}
