package io.damao.realcoffee

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.rc_ffi.FfiVaultEngine
import uniffi.rc_ffi.FfiVaultStatus
import uniffi.rc_ffi.coreVersion
import uniffi.rc_ffi.newEngineWithDeviceType

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            CoffeeTheme { SignedOut() }
        }
    }
}

internal fun openAndroidEngine(
    create: (String, String, UByte, String, String) -> FfiVaultEngine = ::newEngineWithDeviceType,
): FfiVaultEngine = create(":memory:", "https://vault.invalid", 0u, "android", "Android")

private fun signedOut(): Boolean = try {
    openAndroidEngine().use { engine ->
        engine.status() == FfiVaultStatus.SIGNED_OUT && coreVersion() == BuildConfig.VERSION_NAME
    }
} catch (_: LinkageError) {
    false
} catch (_: Exception) {
    false
}

@Composable
internal fun CoffeeTheme(content: @Composable () -> Unit) {
    val colors = if (isSystemInDarkTheme()) {
        darkColorScheme(
            primary = Color(0xFFE7B47D),
            primaryContainer = Color(0xFF583425),
            surface = Color(0xFF201B18),
            onSurface = Color(0xFFFFF3DF),
        )
    } else {
        lightColorScheme(
            primary = Color(0xFF854D30),
            primaryContainer = Color(0xFFF6DECA),
            surface = Color(0xFFFFFAF3),
            onSurface = Color(0xFF38261F),
        )
    }
    MaterialTheme(colorScheme = colors) {
        Surface(Modifier.fillMaxSize()) {
            Box(
                modifier = Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(24.dp),
                contentAlignment = Alignment.Center,
            ) {
                content()
            }
        }
    }
}

@Composable
private fun SignedOut() {
    val ready by produceState<Boolean?>(null) {
        value = withContext(Dispatchers.IO) { signedOut() }
    }
    Column(
        modifier = Modifier.verticalScroll(rememberScrollState()),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Image(painterResource(R.drawable.coffee), contentDescription = null)
        Text(stringResource(R.string.app_name), style = MaterialTheme.typography.headlineLarge)
        when (ready) {
            null -> CircularProgressIndicator()
            true -> {
                Text(stringResource(R.string.signed_out), style = MaterialTheme.typography.titleMedium)
                Text(
                    text = stringResource(R.string.version, BuildConfig.VERSION_NAME),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            false -> Text(stringResource(R.string.unavailable))
        }
    }
}
