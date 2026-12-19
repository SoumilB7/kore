package dev.kore.phone

import dev.kore.phone.ui.PendingFiles
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalCoroutinesApi::class)
class UnsentSendsTest {
    @get:Rule val tmp = TemporaryFolder()
    private val photo = byteArrayOf(1, 2, 3, 4)

    private fun TestScope.files(dir: File = tmp.root, scope: CoroutineScope = backgroundScope) = PendingFiles(dir, scope)

    @Test fun aSendNotYetTakenOutlivesTheProcessAndComesBack() = runTest {
        val f = files()
        val a = f.add("a.jpg", "image/jpeg", photo)
        f.uploaded(a.id, "blob-a")
        val sent = f.take(listOf(a.id))
        f.sending("k1", "look at this", sent)
        f.sending("k2", "already gone", emptyList())
        f.settled("k2")
        val again = files()
        assertTrue(again.file(a.id).exists())
        assertEquals(emptyList<PendingFiles.Unsent>(), again.takeUnsent(except = setOf("k1")))
        val back = again.takeUnsent(except = emptySet())
        assertEquals(listOf("look at this"), back.map { it.text })
        assertEquals(listOf(a.id), back.single().items.map { it.id })
        assertEquals(emptyList<PendingFiles.Unsent>(), files().takeUnsent(except = emptySet()))
    }
}
