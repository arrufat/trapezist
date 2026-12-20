package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.resources.*
import kotlin.test.Test
import kotlin.test.assertEquals

class SignatureLinesTest {
    private fun sig(
        verdict: Int = SignatureInfo.UNCHECKED,
        timestamp: Int = SignatureInfo.TIMESTAMP_NONE,
        revocation: Int = SignatureInfo.REVOCATION_NONE,
        revokedAt: Long = 0,
        changed: Int = SignatureInfo.CHANGE_NONE,
        reason: String = "",
    ) = SignatureInfo(
        signer = "Ana", issuer = "AC FNMT Usuarios", date = 100, reason = reason, location = "",
        page = 0, objNum = 5, verdict = verdict, severity = SignatureInfo.SEVERITY_NONE,
        timestamp = timestamp, timestampTime = 200, timestampServer = "TSA", revocation = revocation,
        revokedAt = revokedAt, changed = changed, removable = false,
    )

    private fun SignatureInfo.lines() = lines { "t$it" }

    @Test
    fun uncheckedSaysOnlyWhenAndWhy() {
        assertEquals(
            listOf(SignatureLine(Res.string.sig_signed_on, listOf("t100")), SignatureLine(Res.string.sig_reason, listOf("Approval"))),
            sig(reason = "Approval").lines(),
        )
    }

    @Test
    fun trustedNamesItsIssuerThenTimestampRevocationAndChanges() {
        assertEquals(
            listOf(
                SignatureLine(Res.string.sig_verdict_trusted, listOf("AC FNMT Usuarios")),
                SignatureLine(Res.string.sig_signed_on, listOf("t100")),
                SignatureLine(Res.string.sig_timestamped_by, listOf("t200", "TSA")),
                SignatureLine(Res.string.sig_not_revoked_stored),
                SignatureLine(Res.string.sig_changed_after),
            ),
            sig(
                verdict = SignatureInfo.TRUSTED,
                timestamp = SignatureInfo.TIMESTAMP_HOLDS,
                revocation = SignatureInfo.REVOCATION_STORED,
                changed = SignatureInfo.CHANGE_CHANGED,
            ).lines(),
        )
    }

    @Test
    fun revokedSaysWhenIfKnown() {
        assertEquals(SignatureLine(Res.string.sig_verdict_revoked_on, listOf("t300")), sig(verdict = SignatureInfo.REVOKED, revokedAt = 300).lines().first())
        assertEquals(SignatureLine(Res.string.sig_verdict_revoked), sig(verdict = SignatureInfo.REVOKED).lines().first())
        assertEquals(
            SignatureLine(Res.string.sig_revoked_after_on, listOf("t300")),
            sig(verdict = SignatureInfo.TRUSTED, revocation = SignatureInfo.REVOCATION_REVOKED_AFTER, revokedAt = 300).lines()[2],
        )
    }
}
