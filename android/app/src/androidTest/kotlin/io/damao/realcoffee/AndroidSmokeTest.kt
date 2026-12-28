package io.damao.realcoffee

import android.os.Bundle
import android.os.Process
import androidx.activity.compose.setContent
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performImeAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.text.AnnotatedString
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.rc_ffi.FfiCipherType
import uniffi.rc_ffi.FfiException
import uniffi.rc_ffi.FfiVaultItem
import uniffi.rc_ffi.FfiVaultLogin
import uniffi.rc_ffi.FfiVaultStatus
import uniffi.rc_ffi.coreVersion
import uniffi.rc_ffi.newEngineWithDeviceType
import uniffi.rc_ffi.searchItems

@RunWith(AndroidJUnit4::class)
class AndroidSmokeTest {
    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    @Test
    fun loadsAndroidCore() {
        assertSignedOut()
        assertEquals("io.damao.realcoffee", compose.activity.packageName)
        assertEquals(BuildConfig.VERSION_NAME, coreVersion())
        var invoked = false
        openAndroidEngine { path, server, type, id, name ->
            assertEquals(":memory:", path)
            assertEquals("https://vault.invalid", server)
            assertEquals(0, type.toInt())
            assertEquals("android", id)
            assertEquals("Android", name)
            invoked = true
            newEngineWithDeviceType(path, server, type, id, name)
        }.use { engine ->
            assertEquals(FfiVaultStatus.SIGNED_OUT, engine.status())
        }
        assertTrue(invoked)
        assertErrorDetails()
        completed()
    }

    @Test
    fun searchesLoginSummaries() {
        assertSignedOut()
        val logins = listOf(login("Atlas", "moss"), login("Beacon", "reed"))
        val hits = searchItems(logins, "moss", null, emptyMap())
        assertTrue(hits.single().item.id == logins.first().id)
        assertTrue(searchItems(logins, "no-match", null, emptyMap()).isEmpty())

        val activity = compose.activity
        compose.runOnUiThread {
            activity.setContent {
                CoffeeTheme { LoginSearch(logins) }
            }
        }
        val search = compose.onNode(hasSetTextAction())
        compose.onNodeWithText("Search logins", useUnmergedTree = true).assertIsDisplayed()
        search.performClick().performTextInput("moss")
        compose.onNodeWithText("Beacon").assertDoesNotExist()
        compose.onNodeWithText("Atlas").assertIsDisplayed().performClick().assertIsSelected()
        compose.onNodeWithText("Selected Atlas").assertIsDisplayed()

        search.performTextReplacement("no-match")
        compose.onNodeWithText("Selected Atlas").assertDoesNotExist()
        compose.onNodeWithText("Atlas").assertDoesNotExist()
        compose.onNodeWithText("Beacon").assertDoesNotExist()
        compose.onNodeWithText("No matching logins").assertIsDisplayed()
        search.performTextReplacement("beacon")
        search.performImeAction()
        compose.onNodeWithText("Beacon").assertIsSelected()
        compose.onNodeWithText("Selected Beacon").assertIsDisplayed()

        compose.onNodeWithText("Clear search").assertIsDisplayed().performClick()
        search.assert(SemanticsMatcher.expectValue(SemanticsProperties.EditableText, AnnotatedString("")))
        compose.onNodeWithText("Selected Beacon").assertDoesNotExist()
        compose.onNodeWithText("Atlas").assertIsDisplayed().assertIsNotSelected()
        compose.onNodeWithText("Beacon").assertIsDisplayed().assertIsNotSelected()
        completed()
    }

    @Test
    fun freshProcessStartsSignedOut() {
        assertSignedOut()
        compose.onNodeWithText("Atlas").assertDoesNotExist()
        compose.onNodeWithText("Beacon").assertDoesNotExist()
        completed()
    }

    private fun assertErrorDetails() {
        val detail = "synthetic error"
        val errors = listOf(
            FfiException.InvalidInput(detail = detail),
            FfiException.Crypto(detail = detail),
            FfiException.Network(detail = detail),
            FfiException.Auth(detail = detail),
            FfiException.Api(status = 400u, detail = detail),
            FfiException.Storage(detail = detail),
            FfiException.Serialization(detail = detail),
            FfiException.Conflict(detail = detail),
            FfiException.NotFound(detail = detail),
        )
        for (error in errors) {
            assertTrue(error.message.orEmpty().contains(detail))
        }
    }

    private fun assertSignedOut() {
        compose.waitUntil(timeoutMillis = 15_000) {
            compose.onAllNodesWithText("Signed out").fetchSemanticsNodes().size == 1
        }
        compose.onNodeWithText("Signed out").assertIsDisplayed()
        compose.onNodeWithText("Core ${BuildConfig.VERSION_NAME}").assertIsDisplayed()
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
    }

    private fun completed() {
        val result = Bundle().apply { putInt("completed_pid", Process.myPid()) }
        InstrumentationRegistry.getInstrumentation().sendStatus(42, result)
    }
}

private fun login(name: String, username: String) = FfiVaultItem(
    id = name.lowercase(),
    organizationId = null,
    folderId = null,
    cipherType = FfiCipherType.Login,
    name = name,
    notes = null,
    favorite = false,
    reprompt = null,
    fields = emptyList(),
    login = FfiVaultLogin(
        username = username,
        password = null,
        totp = null,
        uris = emptyList(),
        passwordRevisionDate = null,
        fido2Credentials = emptyList(),
    ),
    secureNote = null,
    card = null,
    identity = null,
    sshKey = null,
    passwordHistory = emptyList(),
    collectionIds = emptyList(),
    revisionDate = null,
    creationDate = null,
    deletedDate = null,
)
