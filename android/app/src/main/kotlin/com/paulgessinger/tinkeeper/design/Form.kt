package com.paulgessinger.tinkeeper.design

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenu
import androidx.compose.material3.ExposedDropdownMenuAnchorType
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.ModalBottomSheetProperties
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.R
import kotlinx.coroutines.launch

/** A sheet with a title. It slides away before [onClose] is called. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Sheet(
    title: String,
    onClose: () -> Unit,
    canCancel: Boolean = true,
    /** Whether tapping next to it or pulling it down closes it. */
    canDismiss: Boolean = canCancel,
    /** Called when the user closes it, not when [content] does. */
    onCancel: () -> Unit = {},
    action: @Composable (close: () -> Unit) -> Unit = {},
    content: @Composable ColumnScope.(close: () -> Unit) -> Unit,
) {
    val state = rememberBottomSheetState(
        SheetValue.Hidden,
        enabledValues = setOf(SheetValue.Hidden, SheetValue.Expanded),
    )
    val scope = rememberCoroutineScope()
    val keyboard = LocalSoftwareKeyboardController.current
    val close: () -> Unit = {
        keyboard?.hide()
        scope.launch { state.hide() }.invokeOnCompletion { onClose() }
    }
    ModalBottomSheet(
        onDismissRequest = {
            onCancel()
            onClose()
        },
        sheetState = state,
        sheetGesturesEnabled = canDismiss,
        properties = ModalBottomSheetProperties(
            shouldDismissOnBackPress = canDismiss,
            shouldDismissOnClickOutside = canDismiss,
        ),
    ) {
        Row(
            Modifier.fillMaxWidth().padding(start = 8.dp, end = 16.dp, bottom = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconAction(
                R.drawable.ic_close,
                "Cancel",
                onClick = {
                    onCancel()
                    close()
                },
                enabled = canCancel,
            )
            Text(
                title,
                Modifier.weight(1f).semantics { heading() },
                style = MaterialTheme.typography.titleLarge,
                fontWeight = FontWeight.SemiBold,
            )
            action(close)
        }
        content(close)
    }
}

sealed interface FormOutcome {
    data object Saved : FormOutcome
    data object Ignored : FormOutcome
    data class Failed(val message: String) : FormOutcome
}

/** Whether the fields of a form can be changed. */
val LocalFormEnabled = compositionLocalOf { true }

/** A form in a sheet that is sent to the server and stays open if that fails. */
@Composable
fun FormSheet(
    title: String,
    saveTitle: String,
    canSave: Boolean,
    onClose: () -> Unit,
    save: suspend () -> FormOutcome,
    /** While it is unknown whether the first attempt arrived, only the same content may be sent. */
    isLocked: Boolean = false,
    onCancel: () -> Unit = {},
    fields: @Composable ColumnScope.() -> Unit,
) {
    val scope = rememberCoroutineScope()
    val scroll = rememberScrollState()
    var isSaving by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }
    Sheet(
        title,
        onClose,
        canCancel = !isSaving,
        canDismiss = !isSaving && !isLocked,
        onCancel = onCancel,
        action = { close ->
            Button(
                {
                    isSaving = true
                    scope.launch {
                        when (val outcome = save()) {
                            // Stays as it is while the sheet slides away.
                            FormOutcome.Saved -> close()
                            FormOutcome.Ignored -> isSaving = false
                            is FormOutcome.Failed -> {
                                isSaving = false
                                problem = outcome.message
                                scroll.animateScrollTo(0)
                            }
                        }
                    }
                },
                enabled = canSave && !isSaving,
            ) {
                Text(if (isLocked) "Try again" else saveTitle)
            }
        },
    ) {
        Column(
            Modifier.weight(1f, fill = false).verticalScroll(scroll).padding(start = 20.dp, end = 20.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(20.dp),
        ) {
            problem?.let { message ->
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    ProblemLine(message)
                    if (isLocked) Hint("It may have been saved already. Trying again will not count it twice.")
                }
            }
            CompositionLocalProvider(LocalFormEnabled provides (!isSaving && !isLocked)) { fields() }
        }
    }
}

/** Fields that belong together. */
@Composable
fun FormSection(title: String? = null, hint: String? = null, content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxWidth()) {
        if (title != null) {
            Text(
                title,
                Modifier.padding(bottom = 6.dp).semantics { heading() },
                color = Theme.colors.secondary,
                style = MaterialTheme.typography.labelLarge,
            )
        }
        content()
        if (hint != null) Hint(hint, Modifier.padding(top = 6.dp))
    }
}

@Composable
fun Hint(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier, color = Theme.colors.secondary, style = MaterialTheme.typography.bodySmall)
}

@Composable
fun TextInput(
    label: String,
    text: String,
    onChange: (String) -> Unit,
    modifier: Modifier = Modifier,
    placeholder: String? = null,
    enabled: Boolean = true,
) {
    OutlinedTextField(
        text,
        onChange,
        modifier.fillMaxWidth(),
        enabled = enabled && LocalFormEnabled.current,
        label = { Text(label) },
        placeholder = placeholder?.let { { Text(it) } },
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Sentences),
        singleLine = true,
    )
}

/** A number to type or to step. */
@Composable
fun CountInput(label: String, count: Int, range: IntRange, onChange: (Int) -> Unit) {
    // Follows every key, but may be empty for a moment.
    var text by remember { mutableStateOf("$count") }
    LaunchedEffect(count) { if (text.toIntOrNull() != count) text = "$count" }
    val isEnabled = LocalFormEnabled.current
    Row(
        Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
        FilledTonalIconButton({ onChange(count - 1) }, enabled = isEnabled && count > range.first) {
            Icon(painterResource(R.drawable.ic_remove), "One less")
        }
        OutlinedTextField(
            text,
            { typed ->
                val number = typed.filter { it.isDigit() }.take(9)
                text = number
                number.toIntOrNull()?.let {
                    onChange(it.coerceIn(range))
                    if (it !in range) text = "${it.coerceIn(range)}"
                }
            },
            Modifier
                .width(104.dp)
                .onFocusChanged { if (!it.isFocused) text = "$count" },
            enabled = isEnabled,
            textStyle = Theme.wide(MaterialTheme.typography.titleLarge.fontSize).copy(textAlign = TextAlign.Center),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
            singleLine = true,
        )
        FilledTonalIconButton({ onChange(count + 1) }, enabled = isEnabled && count < range.last) {
            Icon(painterResource(R.drawable.ic_add), "One more")
        }
    }
}

/** A weight or volume to type, with a comma or a point. */
@Composable
fun AmountInput(
    label: String,
    amount: Double?,
    onChange: (Double?) -> Unit,
    modifier: Modifier = Modifier,
    placeholder: String? = null,
    enabled: Boolean = true,
) {
    var text by remember { mutableStateOf(amount?.let(AmountText::format).orEmpty()) }
    OutlinedTextField(
        text,
        {
            text = it
            onChange(AmountText.parse(it))
        },
        modifier,
        enabled = enabled && LocalFormEnabled.current,
        label = { Text(label) },
        placeholder = placeholder?.let { { Text(it) } },
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal),
        singleLine = true,
    )
}

/** One of a few, in a menu. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun <T> Picker(
    label: String,
    options: List<T>,
    selected: T,
    title: (T) -> String,
    onChange: (T) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
) {
    var isOpen by remember { mutableStateOf(false) }
    val isEnabled = enabled && LocalFormEnabled.current
    ExposedDropdownMenuBox(isOpen, { isOpen = it && isEnabled }, modifier) {
        OutlinedTextField(
            title(selected),
            {},
            Modifier.fillMaxWidth().menuAnchor(ExposedDropdownMenuAnchorType.PrimaryNotEditable, isEnabled),
            enabled = isEnabled,
            readOnly = true,
            label = { Text(label) },
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(isOpen) },
            singleLine = true,
        )
        ExposedDropdownMenu(isOpen, { isOpen = false }) {
            for (option in options) {
                DropdownMenuItem(
                    { Text(title(option)) },
                    {
                        onChange(option)
                        isOpen = false
                    },
                    contentPadding = ExposedDropdownMenuDefaults.ItemContentPadding,
                )
            }
        }
    }
}

@Composable
fun SwitchRow(label: String, isOn: Boolean, onChange: (Boolean) -> Unit) {
    val isEnabled = LocalFormEnabled.current
    Row(
        Modifier
            .fillMaxWidth()
            .toggleable(isOn, isEnabled, Role.Switch, onValueChange = onChange)
            .heightIn(min = 52.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
        Switch(isOn, onCheckedChange = null, enabled = isEnabled)
    }
}

/** One of several, all of them visible. */
@Composable
fun ChoiceRow(isOn: Boolean, onChoose: () -> Unit, content: @Composable () -> Unit) {
    val isEnabled = LocalFormEnabled.current
    Row(
        Modifier
            .fillMaxWidth()
            .selectable(isOn, isEnabled, Role.RadioButton, onClick = onChoose)
            .heightIn(min = 52.dp)
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        RadioButton(isOn, onClick = null, enabled = isEnabled)
        content()
    }
}
