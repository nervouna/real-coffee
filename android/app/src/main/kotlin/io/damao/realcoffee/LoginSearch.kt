package io.damao.realcoffee

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import uniffi.rc_ffi.FfiVaultItem
import uniffi.rc_ffi.searchItems

@Composable
internal fun LoginSearch(logins: List<FfiVaultItem>) {
    var query by remember { mutableStateOf("") }
    var selectedId by remember(logins, query) { mutableStateOf<String?>(null) }
    val matches = remember(logins, query) { searchItems(logins, query, null, emptyMap()) }
    val focus = LocalFocusManager.current
    val colors = MaterialTheme.colorScheme

    Column(
        modifier = Modifier.widthIn(max = 520.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(stringResource(R.string.app_name), style = MaterialTheme.typography.headlineMedium)
        OutlinedTextField(
            value = query,
            onValueChange = { query = it },
            singleLine = true,
            label = { Text(stringResource(R.string.search_logins)) },
            modifier = Modifier.fillMaxWidth(),
            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
            keyboardActions = KeyboardActions(onSearch = {
                selectedId = matches.firstOrNull()?.item?.id
                focus.clearFocus()
            }),
        )
        if (query.isNotEmpty()) {
            TextButton(onClick = { query = "" }) {
                Text(stringResource(R.string.clear_search))
            }
        }
        if (matches.isEmpty()) {
            Text(stringResource(R.string.no_results))
        }
        Column(Modifier.selectableGroup(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            for (hit in matches) {
                val item = hit.item
                val selected = selectedId == item.id
                Surface(
                    color = if (selected) colors.primaryContainer else colors.surfaceContainer,
                    shape = MaterialTheme.shapes.medium,
                ) {
                    Column(
                        Modifier.fillMaxWidth().selectable(
                            selected = selected,
                            role = Role.RadioButton,
                            onClick = {
                                selectedId = item.id
                                focus.clearFocus()
                            },
                        ).padding(16.dp),
                    ) {
                        Text(item.name, style = MaterialTheme.typography.titleMedium)
                        item.login?.username?.let { Text(it) }
                    }
                }
            }
        }
        matches.firstOrNull { it.item.id == selectedId }?.let {
            Text(stringResource(R.string.selected, it.item.name), color = colors.primary)
        }
    }
}
