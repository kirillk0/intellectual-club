<template>
  <div ref="toolEditorRoot" class="stack">
    <CrudHeader
      title="Tool"
      :dirty="headerDirty"
      :position="positionNumber"
      :total="totalCount"
      :navDisabled="navDisabled"
      :showDelete="!isNew && !sharedReadonly"
      :showDuplicate="!isNew"
      :loading="loading"
      :loadError="Boolean(loadError)"
      :saving="saving || discovering"
      :duplicating="duplicating"
      :deleting="deleting"
      :duplicated="duplicated"
      @save="saveWithValidation"
      @cancel="reset"
      @close="goList"
      @create="createNew"
      @prev="goPrev"
      @next="goNext"
      @delete="remove"
      @duplicate="duplicate"
    >
      <template #extra-actions="{ disabled }">
        <ShareToolbarButton
          v-if="!isNew && !sharedReadonly"
          :shared="sharing.hasOutgoingShares.value"
          :disabled="disabled"
          @click="sharing.openModal"
        />
      </template>
    </CrudHeader>

    <p v-if="loadError" class="error-text">{{ loadError }}</p>
    <RemoteUpdateNotice
      v-if="remoteUpdateAvailable"
      @reload="reloadRemoteDocument"
      @keep-editing="keepEditingRemoteDocument"
    />
    <div v-if="sharedReadonly" class="card share-banner">
      <strong>Shared with you.</strong> This tool is read-only. Duplicate it to create an editable copy.
    </div>

    <fieldset class="stack" :disabled="loading || busy || Boolean(loadError)">
      <div class="card stack">
        <fieldset class="stack" :disabled="sharedReadonly">
          <div v-if="formErrors.length" class="error-text">{{ formErrors.join(' ') }}</div>

          <label :class="{ 'field-error': errors.hasField('name') }">
            Name
            <input v-model="form.name" class="full" @input="handleNameInput" />
            <div v-if="errors.hasField('name')" class="error-text">{{ errors.messageFor('name') }}</div>
          </label>

          <label :class="{ 'field-error': errors.hasField('alias') }">
            Alias
            <input v-model="form.alias" class="full" @input="handleAliasInput" />
            <div v-if="errors.hasField('alias')" class="error-text">{{ errors.messageFor('alias') }}</div>
            <div class="muted" style="margin-top: 4px">Used as the model-visible tool prefix.</div>
          </label>

          <div class="tool-type-field" :class="{ 'field-error': errors.hasField('type') }">
            <div class="tool-type-field__label">Type</div>
            <ToolTypeSelect
              v-model="form.type"
              :options="toolTypes"
              :disabled="!isNew"
              :title="!isNew ? 'Tool type cannot be changed after creation.' : ''"
              @change="errors.clearField('type')"
            />
            <div v-if="errors.hasField('type')" class="error-text">{{ errors.messageFor('type') }}</div>
          </div>
        </fieldset>

        <div class="tabs">
          <button
            class="tab"
            :class="{ active: toolTab === 'settings' }"
            type="button"
            @click="toolTab = 'settings'"
          >
            General
          </button>
          <button
            class="tab"
            :class="{ active: toolTab === 'credentials' }"
            type="button"
            @click="toolTab = 'credentials'"
          >
            Credentials
          </button>
          <button
            v-if="supportsManagedSecrets"
            class="tab"
            :class="{ active: toolTab === 'secrets' }"
            type="button"
            @click="toolTab = 'secrets'"
          >
            {{ translate('Secrets') }} ({{ secretsTabCount }})
          </button>
          <button
            class="tab"
            :class="{ active: toolTab === 'functions' }"
            type="button"
            @click="toolTab = 'functions'"
          >
            <span
              v-if="needsFunctionDiscovery"
              class="tool-discovery-warning"
              role="img"
              :aria-label="translate('Discovery required: this tool has no functions.')"
              :title="translate('Discovery required: this tool has no functions.')"
            >!</span>
            Functions ({{ functionsTabCount }})
          </button>
          <button
            class="tab"
            :class="{ active: toolTab === 'description' }"
            type="button"
            @click="toolTab = 'description'"
          >
            Description
            <span v-if="descriptionHasText" class="tool-tab-indicator" aria-hidden="true"></span>
          </button>
        </div>

        <fieldset class="stack" :disabled="sharedReadonly">
          <div v-if="toolTab === 'settings'" class="stack">
          <p v-if="toolTypesError" class="error-text">{{ toolTypesError }}</p>
          <p v-else-if="toolTypesLoading" class="muted">Loading tool metadata…</p>

          <div v-if="currentToolType" class="tool-type-summary muted">
            <ToolTypeBadge :type="currentToolType.type" :typeTitle="currentToolType.title" />
            <span v-if="currentToolType.description">{{ translate(currentToolType.description) }}</span>
          </div>

          <div v-if="isMcpHttp" class="stack mcp-headers-field">
            <span class="field-label-text">{{ translate('Open headers') }}</span>
            <div class="mcp-headers-editor" data-testid="open-headers-editor">
              <div v-for="(row, index) in form.open_header_rows" :key="row.id" class="mcp-header-row">
                <input
                  v-model="row.name"
                  class="full"
                  :aria-label="translate('Open header {index} name', { index: index + 1 })"
                  :placeholder="translate('Header name')"
                  autocomplete="off"
                  spellcheck="false"
                  @input="handleOpenHeadersChange"
                />
                <input
                  v-model="row.value"
                  class="full"
                  :aria-label="translate('Open header {index} value', { index: index + 1 })"
                  :placeholder="translate('Header value')"
                  autocomplete="off"
                  spellcheck="false"
                  @input="handleOpenHeadersChange"
                />
                <button type="button" class="danger" @click="removeOpenHeader(index)">
                  {{ translate('Remove') }}
                </button>
              </div>
              <div v-if="!form.open_header_rows.length" class="muted">
                {{ translate('No open headers configured.') }}
              </div>
              <button type="button" class="mcp-add-header" @click="addOpenHeader">
                {{ translate('Add header') }}
              </button>
            </div>
            <div v-if="openHeadersError" class="error-text">{{ openHeadersError }}</div>
            <div class="muted">
              {{ translate('Open header names and values are visible to users who can view this tool.') }}
            </div>
          </div>

          <WebSearchProviderSettings
            v-if="isWebSearch"
            :model-value="form.config"
            :provider-schemas="currentToolType?.config_schema.properties?.provider_options?.properties || {}"
            @update:model-value="updateWebSearchConfig"
          />
          <div v-if="isWebSearch && errors.hasField('config')" class="error-text">{{ errors.messageFor('config') }}</div>

          <LuaToolSettings
            v-if="isLua"
            :source="typeof form.config.source === 'string' ? form.config.source : ''"
            :manifest-text="luaManifestText"
            :source-error="configFieldErrorMessage('source')"
            :manifest-error="luaManifestError || configFieldErrorMessage('manifest')"
            :readonly="sharedReadonly || loading || busy || Boolean(loadError)"
            @update:source="updateLuaSource"
            @update:manifest-text="updateLuaManifest"
          />
          <div v-if="isLua && errors.hasField('config')" class="error-text" role="alert">{{ errors.messageFor('config') }}</div>

          <template v-if="!isLua && configFields.length">
            <label
              v-for="field in configFields"
              :key="field.key"
              :class="{ 'field-error': configFieldHasError(field.key) }"
            >
              <span class="field-label-text">
                {{ fieldLabel(field.key, field.schema) }}
                <span v-if="isConfigFieldRequired(field.key)" class="required-marker" aria-hidden="true">*</span>
              </span>

              <template v-if="configWidget(field.schema) === 'knowledge-tag-select'">
                <input :value="selectedKnowledgeTagLabel(field.key)" class="full" readonly />

                <div class="flex" style="gap: 8px; margin-top: 8px">
                  <button
                    type="button"
                    :disabled="saving || loading"
                    @click="openKnowledgeTagPicker(field.key)"
                  >
                    Select
                  </button>
                  <button
                    type="button"
                    :disabled="saving || loading || !selectedKnowledgeTagId(field.key)"
                    @click="clearKnowledgeTag(field.key)"
                  >
                    Clear
                  </button>
                </div>

                <p v-if="knowledgeTagsError" class="error-text">
                  {{ knowledgeTagsError }}
                </p>
              </template>

              <template v-else-if="configWidget(field.schema) === 'bot-select'">
                <input :value="selectedBotLabel(field.key)" class="full" readonly />

                <div class="flex" style="gap: 8px; margin-top: 8px">
                  <button type="button" :disabled="saving || loading" @click="openBotPicker(field.key)">
                    Select
                  </button>
                  <button
                    type="button"
                    :disabled="saving || loading || !selectedBotId(field.key)"
                    @click="clearBot(field.key)"
                  >
                    Clear
                  </button>
                </div>

                <p v-if="botsError" class="error-text">
                  {{ botsError }}
                </p>
              </template>

              <template v-else-if="configWidget(field.schema) === 'llm-configuration-select'">
                <select
                  :value="selectedLlmConfigurationId(field.key) ?? ''"
                  class="full"
                  :disabled="llmConfigurationsQuery.isPending.value"
                  @change="selectLlmConfiguration(field.key, $event)"
                >
                  <option value="">{{ translate('Automatic configuration') }}</option>
                  <option
                    v-if="selectedLlmConfigurationId(field.key) && !llmConfigurations.some(
                      (option) => option.id === selectedLlmConfigurationId(field.key)
                    )"
                    :value="selectedLlmConfigurationId(field.key)"
                  >
                    {{ translate('Configuration #{id}', { id: selectedLlmConfigurationId(field.key) }) }}
                  </option>
                  <option v-for="option in llmConfigurations" :key="option.id" :value="option.id">
                    {{ option.label }}{{ option.enabled ? '' : ` ${translate('(disabled)')}` }}
                  </option>
                </select>
                <div v-if="llmConfigurationsQuery.isPending.value" class="muted">
                  {{ translate('Loading configurations…') }}
                </div>
                <div v-else-if="llmConfigurationsQuery.isError.value" class="error-text">
                  {{ translate('Failed to load configurations.') }}
                </div>
              </template>

              <template v-else>
                <select
                  v-if="Array.isArray(field.schema.enum) && field.schema.enum.length"
                  v-model="(form.config as any)[field.key]"
                  class="full"
                  @change="clearConfigFieldErrors(field.key)"
                >
                  <option v-for="opt in field.schema.enum" :key="String(opt)" :value="opt">
                    {{ String(opt) }}
                  </option>
                </select>

                <div v-else-if="field.schema.type === 'boolean'" style="margin-top: 6px">
                  <input
                    v-model="(form.config as any)[field.key]"
                    type="checkbox"
                    @change="clearConfigFieldErrors(field.key)"
                  />
                </div>

                <input
                  v-else-if="field.schema.type === 'integer' || field.schema.type === 'number'"
                  v-model.number="(form.config as any)[field.key]"
                  class="full"
                  type="number"
                  :step="field.schema.type === 'integer' ? 1 : 0.1"
                  :min="typeof field.schema.minimum === 'number' ? field.schema.minimum : undefined"
                  :max="typeof field.schema.maximum === 'number' ? field.schema.maximum : undefined"
                  @input="clearConfigFieldErrors(field.key)"
                />

                <input
                  v-else-if="field.schema.type === 'string' || !field.schema.type"
                  v-model="(form.config as any)[field.key]"
                  class="full"
                  :type="fieldInputType(field.key, field.schema)"
                  :placeholder="fieldPlaceholder(field.key, field.schema)"
                  @input="clearConfigFieldErrors(field.key)"
                />

                <div v-else class="muted" style="margin-top: 4px">
                  Unsupported field type: {{ String(field.schema.type) }}. Use Advanced JSON editor below.
                </div>
              </template>

              <div v-if="configFieldHasError(field.key)" class="error-text">
                {{ configFieldErrorMessage(field.key) }}
              </div>
              <div v-if="fieldDescription(field.schema)" class="muted" style="margin-top: 4px">
                {{ fieldDescription(field.schema) }}
              </div>
            </label>
          </template>

          <p v-else-if="!isLua" class="muted" style="margin-top: 4px">No additional settings for this tool type.</p>

          <details v-if="!isLua" class="card" style="padding: 10px">
            <summary class="muted">Advanced JSON</summary>
            <div class="stack" style="gap: 10px; margin-top: 10px">
              <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
                <strong>Config JSON</strong>
                <button type="button" @click="resetConfigText" :disabled="saving || loading">Reset JSON</button>
              </div>
              <textarea
                v-model="configText"
                class="full"
                rows="10"
                spellcheck="false"
                placeholder="{ }"
                @input="handleConfigInput"
              ></textarea>
              <div v-if="configError" class="error-text">{{ configError }}</div>
              <div class="muted">This JSON is validated on input and must be an object.</div>
            </div>
          </details>

          <label :class="{ 'field-error': errors.hasField('max_output_tokens') }">
            Max output tokens
            <input
              v-model.number="form.max_output_tokens"
              class="full"
              type="number"
              min="0"
              step="1"
              @input="errors.clearField('max_output_tokens')"
            />
            <div v-if="errors.hasField('max_output_tokens')" class="error-text">
              {{ errors.messageFor('max_output_tokens') }}
            </div>
            <div class="muted" style="margin-top: 4px">Limits tool outputs to prevent oversized responses.</div>
          </label>

          <label :class="{ 'field-error': errors.hasField('rps_limit') }">
            RPS limit
            <input
              v-model.number="form.rps_limit"
              class="full"
              type="number"
              min="0"
              step="0.1"
              placeholder="No limit"
              @input="errors.clearField('rps_limit')"
            />
            <div v-if="errors.hasField('rps_limit')" class="error-text">
              {{ errors.messageFor('rps_limit') }}
            </div>
            <div class="muted" style="margin-top: 4px">Leave empty to disable rate limiting.</div>
          </label>

          <div v-if="supportsDiscovery && form.last_discovery_error" class="error-text">
            Discovery error: {{ form.last_discovery_error }}
          </div>
          <div v-else-if="supportsDiscovery && form.last_discovered_at" class="muted" style="font-size: 0.9rem">
            Last discovered: {{ formatRelativeDateTime(form.last_discovered_at) }}
          </div>

          <div v-if="supportsDiscovery && discoverStatsText" class="muted" style="font-size: 0.9rem">
            {{ discoverStatsText }}
          </div>
        </div>

          <MarkdownEditor
            v-else-if="toolTab === 'description'"
            v-model:content="form.description"
            :content-error="errors.hasField('description') ? errors.messageFor('description') : null"
            :readonly="loading || busy || Boolean(loadError) || sharedReadonly"
            label="Description"
            placeholder="Describe when and how the model should use this tool."
            hint="Visible to the model when this tool is available."
            @clear-content-error="errors.clearField('description')"
          />

	        <div v-else-if="toolTab === 'credentials'" class="stack">
	          <p v-if="toolTypesError" class="error-text">{{ toolTypesError }}</p>
	          <p v-else-if="toolTypesLoading" class="muted">Loading tool metadata…</p>
	          <p v-if="errors.hasField('secrets')" class="error-text">{{ errors.messageFor('secrets') }}</p>
	          <p v-if="!toolTypesError && !toolTypesLoading && !secretsFields.length" class="muted">
              This tool type does not require credentials.
            </p>

	          <template v-if="!toolTypesError && !toolTypesLoading && secretsFields.length">
	            <label v-if="hasAuthToggle">
	              Authentication method
	              <select v-model="authMethod" class="full" @change="authMethodTouched = true">
	                <option value="password">password</option>
                <option value="private_key">private_key</option>
              </select>
            </label>

            <div v-if="isMcpHttp" class="stack mcp-headers-field">
              <span class="field-label-text">{{ translate('Secret headers') }}</span>
              <div class="mcp-headers-editor" data-testid="secret-headers-editor">
                <div v-for="(row, index) in form.secret_header_rows" :key="row.id" class="mcp-header-row">
                  <input
                    v-model="row.name"
                    class="full"
                    :aria-label="translate('Secret header {index} name', { index: index + 1 })"
                    :placeholder="translate('Header name')"
                    autocomplete="off"
                    spellcheck="false"
                    @input="handleSecretHeadersChange"
                  />
                  <div class="mcp-secret-value">
                    <input
                      v-model="row.value"
                      class="full"
                      type="password"
                      :aria-label="translate('Secret header {index} value', { index: index + 1 })"
                      :placeholder="secretHeaderValuePlaceholder(row)"
                      autocomplete="new-password"
                      spellcheck="false"
                      @input="handleSecretHeadersChange"
                    />
                    <span v-if="isStoredSecretHeader(row)" class="badge">{{ translate('stored') }}</span>
                  </div>
                  <button type="button" class="danger" @click="removeSecretHeader(index)">
                    {{ translate('Remove') }}
                  </button>
                </div>
                <div v-if="!form.secret_header_rows.length" class="muted">
                  {{ translate('No secret headers configured.') }}
                </div>
                <button type="button" class="mcp-add-header" @click="addSecretHeader">
                  {{ translate('Add header') }}
                </button>
              </div>
              <div v-if="secretHeadersError" class="error-text">{{ secretHeadersError }}</div>
              <div class="muted">
                {{ translate('Secret header names remain visible; values are write-only and stored on the server.') }}
              </div>
            </div>

            <label v-for="field in visibleSecretsFields" :key="field.key">
              {{ fieldLabel(field.key, field.schema) }}
              <div class="flex" style="justify-content: space-between; gap: 10px; align-items: baseline">
                <div class="muted" style="font-size: 0.85rem">
                  Write-only. Stored on the server and not displayed once saved.
                </div>
                <span
                  class="badge"
                  :class="isSecretPresent(field.key) ? '' : 'muted'"
                  :title="isSecretPresent(field.key) ? 'Credential is set' : 'Credential is not set'"
                >
                  {{ isSecretPresent(field.key) ? 'set' : 'not set' }}
                </span>
              </div>

              <div v-if="isOutletTokenField(field.key)" class="stack" style="gap: 8px; margin-top: 8px">
                <input
                  v-model="(form.secrets_patch as any)[field.key]"
                  type="password"
                  class="full"
                  autocomplete="new-password"
                  spellcheck="false"
                  :aria-label="fieldLabel(field.key, field.schema)"
                  :placeholder="translate('Paste an existing token')"
                  @input="handleSecretInput(field.key)"
                />
                <div class="flex" style="gap: 8px; align-items: center; flex-wrap: wrap">
                  <button
                    type="button"
                    :disabled="saving || loading"
                    @click="generateAndCopyOutletToken(field.key)"
                  >
                    {{ translate(outletTokenButtonText(field.key)) }}
                  </button>
                  <button
                    type="button"
                    class="danger"
                    :disabled="(!isSecretPresent(field.key) && !outletTokenHasDraft(field.key) && !Boolean((form.secrets_clear as any)[field.key])) || saving || loading"
                    @click="markSecretForClear(field.key)"
                    title="Remove the stored credential on the server."
                  >
                    Clear
                  </button>
                </div>
                <div v-if="outletTokenHasDraft(field.key)" class="muted" style="font-size: 0.85rem">
                  {{ translate('Save to activate this token.') }}
                </div>
              </div>
              <template v-else>
                <div v-if="secretWidget(field.key, field.schema) === 'textarea'">
                  <textarea
                    v-model="(form.secrets_patch as any)[field.key]"
                    class="full"
                    rows="8"
                    autocomplete="off"
                    spellcheck="false"
                    :placeholder="secretPlaceholder(field.key, field.schema)"
                    @input="handleSecretInput(field.key)"
                  />
                  <div class="flex" style="justify-content: flex-end; margin-top: 8px">
                    <button
                      type="button"
                      class="danger"
                      :disabled="(!isSecretPresent(field.key) && !Boolean((form.secrets_clear as any)[field.key])) || saving || loading"
                      @click="markSecretForClear(field.key)"
                      title="Remove the stored credential on the server."
                    >
                      Clear
                    </button>
                  </div>
                </div>
                <div v-else class="flex" style="gap: 8px; align-items: center">
                  <input
                    v-model="(form.secrets_patch as any)[field.key]"
                    type="password"
                    class="full"
                    autocomplete="new-password"
                    placeholder="Stored on server"
                    @input="handleSecretInput(field.key)"
                  />
                  <button
                    type="button"
                    class="danger"
                    :disabled="(!isSecretPresent(field.key) && !Boolean((form.secrets_clear as any)[field.key])) || saving || loading"
                    @click="markSecretForClear(field.key)"
                    title="Remove the stored credential on the server."
                  >
                    Clear
                  </button>
                </div>
              </template>

              <div v-if="Boolean((form.secrets_clear as any)[field.key])" class="muted" style="margin-top: 6px">
                Credential will be removed on save.
              </div>

              <div v-if="fieldDescription(field.schema)" class="muted" style="margin-top: 4px">
                {{ fieldDescription(field.schema) }}
              </div>
            </label>
          </template>
        </div>

          <ManagedSecretsSection
            v-else-if="toolTab === 'secrets'"
            :secrets="managedSecretAttachments"
            :loading="managedSecretsLoading"
            :load-error="managedSecretsError"
            :dirty="managedSecretsDirty"
            :readonly="sharedReadonly"
            @update:secrets="replaceManagedSecrets"
          />

          <div v-else class="stack">
          <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
            <strong>Functions</strong>
            <button
              v-if="supportsDiscovery"
              class="icon-button icon-button--labeled crud-icon-button tool-discover-button"
              type="button"
              @click="runDiscover()"
              :disabled="isNew || discovering || dirty || loading || saving"
              :aria-label="discovering ? 'Discovering…' : 'Discover'"
              :title="
                isNew
                  ? 'Save the tool before discovering functions.'
                  : dirty
                    ? 'Save changes before discovery.'
                    : discovering
                      ? 'Discovering…'
                      : 'Discover'
              "
            >
              <SvgIcon name="tool-search" size="16" />
              <span
                v-if="needsFunctionDiscovery"
                class="tool-discovery-warning"
                role="img"
                :aria-label="translate('Discovery required: this tool has no functions.')"
                :title="translate('Discovery required: this tool has no functions.')"
              >!</span>
              <span class="icon-button__label">{{ discovering ? 'Discovering…' : 'Discover' }}</span>
            </button>
          </div>

          <p v-if="toolTypesError" class="error-text">{{ toolTypesError }}</p>
          <p v-else-if="toolTypesLoading" class="muted">Loading tool metadata…</p>

          <p v-if="supportsDiscovery && isMcpHttp" class="muted">
            {{ translate('Functions are discovered automatically after saving.') }}
          </p>
          <p v-if="isLua" class="muted">{{ translate('Lua functions are defined in the manifest on the General tab; discovery is not used.') }}</p>
          <p v-else-if="functionsMode === 'fixed'" class="muted">This tool provides fixed functions and does not use discovery.</p>
          <p v-else-if="supportsDiscovery && isNew && !isMcpHttp" class="muted">Save the tool before discovering functions.</p>
          <p v-else-if="functionsLoading" class="muted">Loading…</p>
          <p v-else-if="functionsError" class="error-text">{{ functionsError }}</p>

          <div v-if="!functionsLoading && !functionsError && !(supportsDiscovery && isNew)" class="stack" style="gap: 10px">
            <p v-if="!functions.length" class="muted">
              {{
                discovering
                  ? 'Discovering…'
                  : isLua
                    ? translate('No functions declared in the manifest.')
                    : functionsMode === 'stored'
                      ? supportsDiscovery
                        ? 'No functions yet. Run discovery.'
                        : 'No functions yet.'
                      : 'Fixed functions are provided by the driver.'
              }}
            </p>

            <div v-else class="stack" style="gap: 10px">
              <div v-for="fn in functions" :key="fn.key" class="card" style="padding: 10px">
                <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
                  <div style="min-width: 0">
                    <div style="font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">
                      {{ fn.name }}
                    </div>
                    <div v-if="fn.description" class="muted" style="font-size: 0.85rem">
                      {{ fn.fixed && !isLua ? translate(fn.description) : fn.description }}
                    </div>
                    <div v-if="fn.discovered_at" class="muted" style="font-size: 0.85rem; margin-top: 4px">
                      Discovered: {{ formatRelativeDateTime(fn.discovered_at) }}
                    </div>
                  </div>

                  <label v-if="!fn.readonly" class="flex" style="gap: 6px; white-space: nowrap">
                    <input
                      type="checkbox"
                      :checked="fn.enabled"
                      :disabled="savingFunctionIds.has(fn.key)"
                      @change="toggleFunction(fn, $event)"
                    />
                    enabled
                  </label>
                  <span v-else class="badge muted" :title="translate(isLua ? 'Defined in the manifest' : 'Built-in fixed function')">fixed</span>
                </div>

                <label
                  v-if="!fn.fixed && !fn.background"
                  class="flex"
                  style="gap: 6px; margin-top: 10px"
                  :title="translate('Enable only for trusted read-only functions whose interruption cannot change user data or stop other work.')"
                >
                  <input
                    type="checkbox"
                    :checked="fn.safe_to_interrupt"
                    :disabled="sharedReadonly || savingFunctionIds.has(fn.key)"
                    :aria-label="translate('Automatically interrupt on steering')"
                    @change="toggleFunctionInterruption(fn, $event)"
                  />
                  {{ translate('Automatically interrupt on steering') }}
                </label>
                <p v-else-if="fn.safe_to_interrupt" class="muted" style="margin: 8px 0 0; font-size: 0.85rem">
                  {{ translate('Automatically interrupted on steering') }}
                </p>

                <details
                  v-if="fn.parameters_schema"
                  style="margin-top: 10px"
                  @toggle="handleFunctionSchemaToggle(fn.key, $event)"
                >
                  <summary class="muted">Schema</summary>
                  <pre
                    v-if="isFunctionSchemaOpen(fn.key)"
                    class="code-block tool-function-schema-code"
                  ><code class="language-json">{{ formatJson(fn.parameters_schema) }}</code></pre>
                </details>
              </div>
            </div>
          </div>
          </div>
        </fieldset>
      </div>
    </fieldset>

    <KnowledgeTagsPickerModal
      v-model:open="knowledgeTagPickerOpen"
      :tags="knowledgeTags"
      :selectedTagIds="knowledgeTagPickerSelectedIds"
      :loading="knowledgeTagsLoading"
      :error="knowledgeTagsError"
      selectionMode="single"
      title="Select knowledge tag"
      @select="selectKnowledgeTag"
    />

    <BotSelectorModal
      v-if="botPickerOpen"
      :model-value="botPickerValue"
      :options="botPickerOptions"
      title="Select bot"
      confirm-label="Select"
      @cancel="closeBotPicker"
      @save="selectBot"
    />

    <ShareWithGroupsModal
      v-model:open="sharing.modalOpen.value"
      title="Share tool"
      :groups="sharing.groups.value"
      :selectedGroupIds="sharing.selectedGroupIds.value"
      :loading="sharing.loading.value"
      :saving="sharing.saving.value"
      @save="sharing.save"
    />
  </div>

</template>

<script setup lang="ts">
import { computed, defineAsyncComponent, h, nextTick, ref, watch } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import { useRoute } from 'vue-router';
import CrudHeader from '@/components/CrudHeader.vue';
import RemoteUpdateNotice from '@/components/RemoteUpdateNotice.vue';
import ShareToolbarButton from '@/components/ShareToolbarButton.vue';
import ShareWithGroupsModal from '@/components/ShareWithGroupsModal.vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import KnowledgeTagsPickerModal from '@/components/KnowledgeTagsPickerModal.vue';
import BotSelectorModal from '@/components/BotSelectorModal.vue';
import { parseImageAsset } from '@/features/media/image';
import type { ImageAsset } from '@/types/api';
import { api, getApiErrorMessage, isHttpError } from '@/api/client';
import {
  createJsonApiIncludedIndex,
  jsonApiList,
  relationshipId,
  relatedResources,
  toIntId,
  type JsonApiResource,
  type JsonApiSingleResponse,
} from '@/api/jsonApi';
import { useCrudEditor } from '@/features/catalogs/model/useCrudEditor';
import { useEditorTabState } from '@/features/catalogs/model/useEditorUiState';
import { useResourceGroupSharing } from '@/features/catalogs/model/useResourceGroupSharing';
import { useUnsavedChangesGuard } from '@/features/catalogs/model/useUnsavedChangesGuard';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';
import { LOADING_NOTICE_DELAY_MS } from '@/features/app/delayedVisibility';
import { translate } from '@/i18n';
import { copyTextWithFallback } from '@/utils/clipboard';
import { formatRelativeDateTime } from '@/utils/dates';
import { highlightCodeBlocks } from '@/utils/syntaxHighlight';
import ToolTypeBadge from '@/components/ToolTypeBadge.vue';
import ToolTypeSelect from '@/components/ToolTypeSelect.vue';
import WebSearchProviderSettings from '@/features/tools/components/WebSearchProviderSettings.vue';
import LuaToolSettings from '@/features/tools/components/LuaToolSettings.vue';
import ManagedSecretsSection from '@/features/catalogs/components/secrets/ManagedSecretsSection.vue';
import { useManagedSecretsState } from '@/features/catalogs/model/useManagedSecretsState';

const MarkdownEditor = defineAsyncComponent({
  loader: () => import('@/features/catalogs/components/knowledge-block/KnowledgeBlockCodeEditor.vue'),
  delay: LOADING_NOTICE_DELAY_MS,
  loadingComponent: {
    setup: () => () => h('div', { class: 'muted', 'aria-live': 'polite' }, 'Loading editor…'),
  },
});

type JsonSchema = {
  type?: string;
  title?: string;
  description?: string;
  properties?: Record<string, JsonSchema>;
  required?: unknown[];
  enum?: unknown[];
  minimum?: number;
  maximum?: number;
  default?: unknown;
  format?: string;
  [key: string]: unknown;
};

type ToolDriverMeta = {
  type: string;
  title: string;
  description: string;
  functions_mode: string;
  supports_discovery: boolean;
  supports_artifacts: boolean;
  supports_handoff: boolean;
  config_schema: JsonSchema;
  secrets_schema: JsonSchema | null;
  default_config: Record<string, unknown>;
  fixed_functions: Array<{
    name: string;
    description: string;
    enabled: boolean;
    enabled_by_default?: boolean;
    safe_to_interrupt?: boolean;
    parameters_schema: unknown;
    is_background_function: boolean;
  }>;
};

type ToolInstanceForm = {
  name: string;
  description: string;
  alias: string;
  type: string;
  config: Record<string, unknown>;
  max_output_tokens: number;
  rps_limit: number | null | '';
  last_discovered_at: string;
  last_discovery_error: string;
  secrets_present: string[];
  secrets_patch: Record<string, string>;
  secrets_clear: Record<string, boolean>;
  open_header_rows: HeaderRow[];
  secret_header_rows: HeaderRow[];
  removed_secret_header_names: string[];
  can_edit: boolean;
  shared_incoming: boolean;
  shared_outgoing: boolean;
};

type HeaderRow = {
  id: string;
  name: string;
  value: string;
  original_name: string;
};

type ToolFunctionRow = {
  id: number | null;
  key: string;
  name: string;
  description: string;
  enabled: boolean;
  safe_to_interrupt: boolean;
  parameters_schema: unknown;
  discovered_at: string;
  readonly: boolean;
  fixed: boolean;
  background: boolean;
};

const TOOL_DOCUMENT_INCLUDE = 'functions';

const route = useRoute();
const toolEditorRoot = ref<HTMLElement | null>(null);

function normalizeString(value: unknown): string {
  return String(value ?? '').trim();
}

function normalizeObject(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return {};
  return value as Record<string, unknown>;
}

let headerRowSequence = 0;

function createHeaderRow(name = '', value = '', originalName = ''): HeaderRow {
  headerRowSequence += 1;
  return {
    id: `header-row-${headerRowSequence}`,
    name,
    value,
    original_name: originalName,
  };
}

function headerRowsFromObject(value: unknown): HeaderRow[] {
  const headers = normalizeObject(value);
  return Object.entries(headers).map(([name, headerValue]) =>
    createHeaderRow(name, typeof headerValue === 'string' ? headerValue : String(headerValue ?? ''))
  );
}

function headerRowsFromNames(value: unknown): HeaderRow[] {
  if (!Array.isArray(value)) return [];

  return value
    .map((name) => String(name ?? '').trim())
    .filter(Boolean)
    .map((name) => createHeaderRow(name, '', name));
}

function headerRowsToObject(rows: HeaderRow[]): Record<string, string> {
  const headers: Record<string, string> = {};

  for (const row of rows || []) {
    const name = String(row.name || '').trim();
    if (!name) continue;
    headers[name] = String(row.value ?? '').trim();
  }

  return headers;
}

function headerNamesFromRows(rows: HeaderRow[]): string[] {
  return (rows || []).map((row) => String(row.name || '').trim()).filter(Boolean);
}

function normalizedHeaderRows(rows: HeaderRow[]) {
  return (rows || []).map((row) => ({
    name: String(row.name || '').trim(),
    value: String(row.value ?? ''),
    original_name: String(row.original_name || '').trim(),
  }));
}

function aliasFromName(value: unknown): string {
  const base = String(value ?? '')
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, '_')
    .replace(/_+/g, '_')
    .replace(/^[_-]+|[_-]+$/g, '')
    .slice(0, 64);

  return /^[a-z]/.test(base) ? base : 'tool';
}

function parseNullableNumber(value: unknown): number | null {
  if (value === null || value === undefined || value === '') return null;
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;

  const text = String(value).trim();
  if (!text) return null;

  const parsed = Number(text);
  return Number.isFinite(parsed) ? parsed : null;
}

function humanizeKey(key: string): string {
  const parts = String(key || '')
    .split('_')
    .map((part) => part.trim())
    .filter(Boolean);

  return parts
    .map((part) => {
      const upper = part.toUpperCase();
      if (upper === 'URL') return 'URL';
      if (upper === 'TTL') return 'TTL';
      if (upper === 'HTTP') return 'HTTP';
      if (upper === 'SSH') return 'SSH';
      if (upper === 'API') return 'API';
      if (upper === 'OCR') return 'OCR';
      return part.charAt(0).toUpperCase() + part.slice(1);
    })
    .join(' ');
}

function fieldLabel(key: string, schema: JsonSchema): string {
  const title = typeof schema.title === 'string' ? schema.title.trim() : '';
  return translate(title || humanizeKey(key));
}

function fieldDescription(schema: JsonSchema): string {
  const description = typeof schema.description === 'string' ? schema.description.trim() : '';
  return description ? translate(description) : '';
}

function fieldInputType(key: string, schema: JsonSchema): string {
  const format = typeof schema.format === 'string' ? schema.format : '';
  if (format === 'uri') return 'url';
  if (key.endsWith('_url') || key.endsWith('url')) return 'url';
  return 'text';
}

function fieldPlaceholder(key: string, schema: JsonSchema): string {
  const xUi = schema['x-ui'];
  if (xUi && typeof xUi === 'object') {
    const placeholder = (xUi as any).placeholder;
    if (typeof placeholder === 'string') return placeholder;
  }

  if (key.endsWith('_url') || key.endsWith('url')) return 'https://example.com';
  return '';
}

function fromApi(resource: JsonApiResource): Partial<ToolInstanceForm> {
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const config = normalizeObject(attrs.config);
  const toolType = normalizeString(attrs.type || 'mcp-http') || 'mcp-http';

  const secrets_present = Array.isArray(attrs.secrets_present)
    ? attrs.secrets_present.map((s) => normalizeString(s)).filter((s) => Boolean(s))
    : [];

  return {
    name: normalizeString(attrs.name),
    description: String(attrs.description || ''),
    alias: normalizeString(attrs.alias),
    type: toolType,
    config,
    max_output_tokens:
      typeof attrs.max_output_tokens === 'number' ? attrs.max_output_tokens : Number(attrs.max_output_tokens || 0),
    rps_limit: parseNullableNumber(attrs.rps_limit),
    last_discovered_at: normalizeString(attrs.last_discovered_at),
    last_discovery_error: normalizeString(attrs.last_discovery_error),
    secrets_present,
    secrets_patch: {},
    secrets_clear: {},
    open_header_rows: headerRowsFromObject(config.open_headers),
    secret_header_rows: headerRowsFromNames(config.secret_header_names),
    removed_secret_header_names: [],
    can_edit: attrs.can_edit !== false,
    shared_incoming: Boolean(attrs.shared_incoming),
    shared_outgoing: Boolean(attrs.shared_outgoing),
  };
}

const isNewRoute = computed(() => {
  const id = route.params.id;
  return !id || String(id) === 'new';
});

const toolTypesQuery = useQuery<ToolDriverMeta[]>({
  queryKey: serverStateKeys.reference('tool-types', 'driver-metadata'),
  queryFn: async ({ signal }) => {
    const payload = await api.get<{ types: ToolDriverMeta[] }>('/api/bff/tools/types', { signal });
    return Array.isArray(payload?.types) ? payload.types : [];
  },
});

const toolTypes = computed(() => toolTypesQuery.data.value ?? []);
const toolTypesLoading = computed(() => toolTypesQuery.isPending.value);
const toolTypesError = computed(() => {
  if (toolTypesQuery.data.value || !toolTypesQuery.error.value) return null;
  return toolTypesQuery.error.value instanceof Error
    ? toolTypesQuery.error.value.message
    : 'Failed to load tool metadata.';
});
const toolTypesByType = computed<Record<string, ToolDriverMeta>>(() => {
  const out: Record<string, ToolDriverMeta> = {};
  for (const item of toolTypes.value || []) {
    if (!item || typeof item !== 'object') continue;
    if (typeof item.type !== 'string' || !item.type.trim()) continue;
    out[item.type] = item;
  }
  return out;
});

const editor = useCrudEditor<ToolInstanceForm>({
  type: 'tool-instances',
  basePath: '/api/ash/tool-instances',
  indexPath: '/catalogs/tools',
  editPath: (id) => `/catalogs/tools/${id}`,
  defaultForm: () => ({
    name: '',
    description: '',
    alias: '',
    type: 'mcp-http',
    config: {},
    max_output_tokens: 20_000,
    rps_limit: null,
    last_discovered_at: '',
    last_discovery_error: '',
    secrets_present: [],
    secrets_patch: {},
    secrets_clear: {},
    open_header_rows: [],
    secret_header_rows: [],
    removed_secret_header_names: [],
    can_edit: true,
    shared_incoming: false,
    shared_outgoing: false,
  }),
  fromApi,
  toAttributes: (form) => {
    const config = { ...normalizeObject(form.config) };

    if (String(form.type || '').trim() === 'mcp-http') {
      config.open_headers = headerRowsToObject(form.open_header_rows);
      config.secret_header_names = headerNamesFromRows(form.secret_header_rows);
    }

    const attrs: Record<string, unknown> = {
      name: form.name,
      description: form.description,
      alias: form.alias,
      config,
      max_output_tokens: form.max_output_tokens,
      rps_limit: parseNullableNumber(form.rps_limit),
    };

    // Create requires type, update does not accept it.
    if (isNewRoute.value) attrs.type = form.type || 'mcp-http';

    const patch: Record<string, unknown> = {};

    for (const [key, value] of Object.entries(form.secrets_patch || {})) {
      const trimmed = String(value || '').trim();
      if (trimmed) patch[key] = trimmed;
    }

    for (const [key, value] of Object.entries(form.secrets_clear || {})) {
      if (!value) continue;
      patch[key] = '';
    }

    const secretHeadersPatch: Record<string, string> = {};

    for (const removedName of form.removed_secret_header_names || []) {
      const name = String(removedName || '').trim();
      if (name) secretHeadersPatch[name] = '';
    }

    for (const row of form.secret_header_rows || []) {
      const name = String(row.name || '').trim();
      const originalName = String(row.original_name || '').trim();
      const value = String(row.value ?? '').trim();

      if (originalName && originalName !== name) secretHeadersPatch[originalName] = '';
      if (name && value) secretHeadersPatch[name] = value;
    }

    if (Object.keys(secretHeadersPatch).length) patch.secret_headers = secretHeadersPatch;

    if (Object.keys(patch).length) attrs.secrets = patch;

    return attrs;
  },
  normalizeForDirty: (form) => ({
    name: form.name,
    description: form.description,
    alias: form.alias,
    type: form.type,
    config: form.config,
    max_output_tokens: form.max_output_tokens,
    rps_limit: parseNullableNumber(form.rps_limit),
    secrets_patch: form.secrets_patch,
    secrets_clear: form.secrets_clear,
    open_header_rows: normalizedHeaderRows(form.open_header_rows),
    secret_header_rows: normalizedHeaderRows(form.secret_header_rows),
    removed_secret_header_names: [...(form.removed_secret_header_names || [])].sort(),
    can_edit: form.can_edit,
    shared_incoming: form.shared_incoming,
    shared_outgoing: form.shared_outgoing,
  }),
  duplicatePath: (id) => `/api/ash/tool-instances/${id}/duplicate`,
  documentQuery: () => {
    const params = new URLSearchParams();
    params.set('include', TOOL_DOCUMENT_INCLUDE);
    params.set(
      'fields[tool-instances]',
      'name,description,alias,type,config,max_output_tokens,rps_limit,last_discovered_at,last_discovery_error,secrets_present,can_edit,shared_incoming,shared_outgoing,functions'
    );
    return params;
  },
  onDocument: (payload) => {
    applyToolDocument(payload);
    syncDefaultsForFormAndBase();
    resetConfigText();
  },
  documentRefetchInterval: (payload) => payload?.data.attributes?.type === 'outlet' ? 5_000 : false,
  afterSave: async (payload) => {
    if (payload.data.attributes?.type === 'mcp-http') {
      await runDiscover(toIntId(payload.data.id) ?? undefined);
    }
  },
});

const form = editor.form;
const errors = editor.errors;
const formErrors = computed(() => errors.formErrors.value);
const isNew = editor.isNew;
const loaded = editor.loaded;
const loading = editor.loading;
const loadError = editor.loadError;
const remoteUpdateAvailable = editor.remoteUpdateAvailable;
const reloadRemoteDocument = editor.reloadRemoteDocument;
const keepEditingRemoteDocument = editor.keepEditingRemoteDocument;
const supportsManagedSecrets = computed(() => ['ssh', 'outlet', 'lua'].includes(String(form.type || '').trim()));
const managedSecretsParentId = editor.numericId;
const managedSecrets = useManagedSecretsState({
  parent: 'tool-instances',
  parentId: managedSecretsParentId,
  enabled: computed(() => supportsManagedSecrets.value && !editor.deleting.value),
});
const managedSecretAttachments = managedSecrets.secrets;
const managedSecretsLoading = managedSecrets.loading;
const managedSecretsError = managedSecrets.error;
const managedSecretsDirty = managedSecrets.dirty;
const replaceManagedSecrets = managedSecrets.replaceSecrets;
const saving = computed(() => editor.saving.value || managedSecrets.syncing.value);
const duplicating = editor.duplicating;
const deleting = editor.deleting;
const duplicated = editor.duplicated;
const busy = computed(() => saving.value || duplicating.value || deleting.value);
const dirty = computed(() => editor.dirty.value || managedSecretsDirty.value || luaManifestDraftDirty.value);
editor.registerDirtySource(() => managedSecretsDirty.value);
editor.registerDirtySource(() => luaManifestDraftDirty.value);
useUnsavedChangesGuard(computed(() => dirty.value && !busy.value));
const sharedReadonly = computed(() => !isNew.value && form.can_edit === false);
const sharing = useResourceGroupSharing({
  resourceKey: 'tool-instance-shares',
  resourceId: editor.numericId,
  endpoint: (toolId) => `/api/bff/tool-instances/${toolId}/shares`,
  enabled: computed(
    () =>
      !isNew.value &&
      !sharedReadonly.value &&
      !editor.deleting.value &&
      editor.numericId.value != null
  ),
  fallbackShared: computed(() => form.shared_outgoing),
});

const totalCount = editor.totalCount;
const positionNumber = editor.positionNumber;
const navDisabled = editor.navDisabled;
const goPrev = editor.goPrev;
const goNext = editor.goNext;

const headerDirty = computed(() => dirty.value && !loading.value && !loadError.value);

const remove = editor.remove;
const duplicate = editor.duplicate;
const aliasTouched = ref(false);

const configText = ref('{}\n');
const configError = ref<string | null>(null);
const luaManifestText = ref('{}\n');
const luaManifestBaseText = ref('{}\n');
const luaManifestDraftDirty = computed(
  () => isLua.value && luaManifestText.value !== luaManifestBaseText.value
);
const luaManifestValidation = computed(() => {
  try {
    const parsed: unknown = JSON.parse(luaManifestText.value);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return { value: null, error: translate('Manifest must be a JSON object.') };
    }
    return { value: parsed as Record<string, unknown>, error: null };
  } catch {
    return { value: null, error: translate('Invalid manifest JSON. Enter a valid JSON object.') };
  }
});
const luaManifestError = computed(() => luaManifestValidation.value.error);

const resetConfigText = () => {
  configText.value = `${JSON.stringify(form.config || {}, null, 2)}\n`;
  configError.value = null;
  luaManifestText.value = `${JSON.stringify(form.config.manifest ?? {}, null, 2)}\n`;
  luaManifestBaseText.value = luaManifestText.value;
};

function updateLuaSource(source: string) {
  if (sharedReadonly.value || loading.value || busy.value) return;
  form.config = { ...form.config, source };
  clearConfigFieldErrors('source');
}

function updateLuaManifest(text: string) {
  if (sharedReadonly.value || loading.value || busy.value) return;
  luaManifestText.value = text;
  clearConfigFieldErrors('manifest');
  const parsed = luaManifestValidation.value;
  if (!parsed.error && parsed.value) {
    form.config = { ...form.config, manifest: parsed.value };
  }
}

const handleConfigInput = () => {
  const text = configText.value || '';
  try {
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      configError.value = 'Config must be a JSON object.';
      return;
    }
    form.config = parsed;
    syncMcpHeaderRowsFromConfig();
    configError.value = null;
  } catch (e) {
    configError.value = e instanceof Error ? e.message : 'Invalid JSON.';
  }
};

const reset = () => {
  if (busy.value || discovering.value) return;
  editor.reset();
  managedSecrets.reset();
  aliasTouched.value = false;
  resetConfigText();
};
const createNew = () => {
  if (busy.value || discovering.value) return;
  aliasTouched.value = false;
  editor.createNew();
};
const goList = editor.goList;

const toolTab = useEditorTabState<'settings' | 'description' | 'credentials' | 'secrets' | 'functions'>('tool-instance', 'settings');
const descriptionHasText = computed(() => String(form.description || '').trim() !== '');
const functionsTabCount = computed(() => functions.value.length);

function handleNameInput() {
  errors.clearField('name');
  if (isNew.value && !aliasTouched.value) {
    form.alias = aliasFromName(form.name);
    errors.clearField('alias');
  }
}

function handleAliasInput() {
  aliasTouched.value = true;
  errors.clearField('alias');
}

const currentToolType = computed<ToolDriverMeta | null>(() => {
  const meta = toolTypesByType.value[String(form.type || '').trim()];
  return meta || null;
});

const isLua = computed(() => form.type === 'lua');
const isWebSearch = computed(() => form.type === 'native-web-search');
function updateWebSearchConfig(config: Record<string, unknown>) {
  form.config = config;
  errors.clearField('config');
  resetConfigText();
}

const isMcpHttp = computed(() => String(form.type || '').trim() === 'mcp-http');
const secretsTabCount = computed(() => managedSecretAttachments.value.length);
watch(supportsManagedSecrets, (supported) => {
  if (!supported && toolTab.value === 'secrets') toolTab.value = 'settings';
});

const functionsMode = computed(() => {
  const raw = currentToolType.value?.functions_mode;
  return typeof raw === 'string' ? raw : '';
});

const supportsDiscovery = computed(() => Boolean(currentToolType.value?.supports_discovery));

type SchemaField = { key: string; schema: JsonSchema };

function schemaFieldOrder(schema: JsonSchema): number | null {
  const xUi = schema['x-ui'];
  if (!xUi || typeof xUi !== 'object' || Array.isArray(xUi)) return null;

  const order = (xUi as any).order;
  if (typeof order === 'number' && Number.isFinite(order)) return order;

  const parsed = Number(order);
  return Number.isFinite(parsed) ? parsed : null;
}

function compareSchemaFields(a: SchemaField, b: SchemaField): number {
  const aOrder = schemaFieldOrder(a.schema);
  const bOrder = schemaFieldOrder(b.schema);

  if (aOrder !== null || bOrder !== null) {
    return (aOrder ?? Number.MAX_SAFE_INTEGER) - (bOrder ?? Number.MAX_SAFE_INTEGER) || a.key.localeCompare(b.key);
  }

  return a.key.localeCompare(b.key);
}

type KnowledgeTagRow = {
  id: number;
  name: string;
  full_name: string;
  parent_id: number | null;
};

const knowledgeTagPickerOpen = ref(false);
const knowledgeTagPickerFieldKey = ref<string | null>(null);
const knowledgeTagsQueryEnabled = ref(false);

function configWidget(schema: JsonSchema): string {
  const xUi = schema['x-ui'];
  if (xUi && typeof xUi === 'object' && !Array.isArray(xUi)) {
    const widget = (xUi as any).widget;
    if (typeof widget === 'string') return widget;
  }
  return '';
}

const headerNamePattern = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
const invalidHeaderValuePattern = /[\u0000-\u0008\u000a-\u001f\u007f]/;
const openHeadersError = ref<string | null>(null);
const secretHeadersError = ref<string | null>(null);

function syncMcpHeaderConfig() {
  if (!isMcpHttp.value) return;

  form.config = {
    ...normalizeObject(form.config),
    open_headers: headerRowsToObject(form.open_header_rows),
    secret_header_names: headerNamesFromRows(form.secret_header_rows),
  };
}

function syncMcpHeaderRowsFromConfig() {
  if (!isMcpHttp.value) return;

  form.open_header_rows = headerRowsFromObject(form.config.open_headers);

  const configuredNames = Array.isArray(form.config.secret_header_names)
    ? form.config.secret_header_names.map((name) => String(name ?? '').trim()).filter(Boolean)
    : [];
  const configuredNameSet = new Set(configuredNames);
  const currentRows = [...(form.secret_header_rows || [])];

  for (const row of currentRows) {
    const originalName = String(row.original_name || '').trim();
    if (!originalName || configuredNameSet.has(String(row.name || '').trim())) continue;
    if (!form.removed_secret_header_names.includes(originalName)) {
      form.removed_secret_header_names.push(originalName);
    }
  }

  form.secret_header_rows = configuredNames.map((name) => {
    const existing = currentRows.find((row) => String(row.name || '').trim() === name);
    return existing || createHeaderRow(name);
  });
}

function handleOpenHeadersChange() {
  openHeadersError.value = null;
  errors.clearField('config');
  syncMcpHeaderConfig();
}

function handleSecretHeadersChange() {
  secretHeadersError.value = null;
  errors.clearField('config');
  errors.clearField('secrets');
  syncMcpHeaderConfig();
}

function addOpenHeader() {
  form.open_header_rows.push(createHeaderRow());
  openHeadersError.value = null;
}

function removeOpenHeader(index: number) {
  form.open_header_rows.splice(index, 1);
  handleOpenHeadersChange();
}

function addSecretHeader() {
  form.secret_header_rows.push(createHeaderRow());
  secretHeadersError.value = null;
}

function removeSecretHeader(index: number) {
  const [removed] = form.secret_header_rows.splice(index, 1);
  const originalName = String(removed?.original_name || '').trim();

  if (originalName && !form.removed_secret_header_names.includes(originalName)) {
    form.removed_secret_header_names.push(originalName);
  }

  handleSecretHeadersChange();
}

function isStoredSecretHeader(row: HeaderRow): boolean {
  const name = String(row.name || '').trim();
  const originalName = String(row.original_name || '').trim();
  return Boolean(name && originalName === name);
}

function secretHeaderValuePlaceholder(row: HeaderRow): string {
  return isStoredSecretHeader(row)
    ? translate('Leave blank to keep the stored value')
    : translate('Secret value');
}

function validateHeaderRows(rows: HeaderRow[], kind: 'open' | 'secret'): string | null {
  const seen = new Set<string>();

  for (const [index, row] of (rows || []).entries()) {
    const name = String(row.name || '').trim();
    const value = String(row.value ?? '').trim();
    const originalName = String(row.original_name || '').trim();

    if (!name) return translate('Header {index}: name is required.', { index: index + 1 });
    if (!headerNamePattern.test(name)) {
      return translate('Header {index}: the name is invalid.', { index: index + 1 });
    }

    const normalizedName = name.toLowerCase();
    if (seen.has(normalizedName)) {
      return translate('Header {index}: the name is duplicated.', { index: index + 1 });
    }
    seen.add(normalizedName);

    if (invalidHeaderValuePattern.test(value)) {
      return translate('Header {index}: the value contains invalid control characters.', { index: index + 1 });
    }

    if (kind === 'secret' && !value && originalName !== name) {
      return translate('Header {index}: enter a value for a new or renamed secret header.', { index: index + 1 });
    }
  }

  return null;
}

function validateMcpHeaders(): boolean {
  if (!isMcpHttp.value) return true;

  openHeadersError.value = validateHeaderRows(form.open_header_rows, 'open');
  secretHeadersError.value = validateHeaderRows(form.secret_header_rows, 'secret');

  if (!openHeadersError.value && !secretHeadersError.value) {
    const openNames = new Set(
      headerNamesFromRows(form.open_header_rows).map((name) => name.toLowerCase())
    );
    const conflict = headerNamesFromRows(form.secret_header_rows).find((name) =>
      openNames.has(name.toLowerCase())
    );

    if (conflict) {
      secretHeadersError.value = translate('Header {name} cannot be both open and secret.', {
        name: conflict,
      });
    }
  }

  if (openHeadersError.value) toolTab.value = 'settings';
  else if (secretHeadersError.value) toolTab.value = 'credentials';

  return !openHeadersError.value && !secretHeadersError.value;
}

function parseKnowledgeTagRow(resource: JsonApiResource): KnowledgeTagRow | null {
  const id = toIntId(resource.id);
  if (!id) return null;

  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const parentId =
    (typeof attrs.parent_id === 'number' ? attrs.parent_id : toIntId(attrs.parent_id as any)) ??
    relationshipId(resource, 'parent');

  return {
    id,
    name: String(attrs.name || '').trim(),
    full_name: String(attrs.full_name || '').trim(),
    parent_id: parentId ?? null,
  };
}

const knowledgeTagsQuery = useQuery<KnowledgeTagRow[]>({
  queryKey: serverStateKeys.reference('knowledge-tags', 'tree'),
  enabled: knowledgeTagsQueryEnabled,
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'full_name');
    const payload = await jsonApiList('/api/ash/knowledge-tags', params, { signal });
    return (payload.data || [])
      .map(parseKnowledgeTagRow)
      .filter((tag): tag is KnowledgeTagRow => Boolean(tag));
  },
});

const knowledgeTags = computed(() => knowledgeTagsQuery.data.value ?? []);
const knowledgeTagsLoading = computed(
  () => knowledgeTagsQueryEnabled.value && knowledgeTagsQuery.isPending.value
);
const knowledgeTagsError = computed(() => {
  if (!knowledgeTagsQueryEnabled.value) return null;
  if (knowledgeTagsQuery.data.value || !knowledgeTagsQuery.error.value) return null;
  return knowledgeTagsQuery.error.value instanceof Error
    ? knowledgeTagsQuery.error.value.message
    : 'Failed to load knowledge tags.';
});

async function loadKnowledgeTags() {
  const shouldRetry = knowledgeTagsQueryEnabled.value && knowledgeTagsQuery.isError.value;
  knowledgeTagsQueryEnabled.value = true;
  if (shouldRetry) {
    await knowledgeTagsQuery.refetch({ cancelRefetch: false });
  }
}

function selectedKnowledgeTagId(fieldKey: string): number | null {
  return toIntId((form.config as any)[fieldKey] as any) ?? null;
}

function selectedKnowledgeTagLabel(fieldKey: string): string {
  const id = selectedKnowledgeTagId(fieldKey);
  if (!id) return 'No tag selected';

  const tag = knowledgeTags.value.find((item) => item.id === id);
  if (!tag) return `Tag #${id}`;

  const label = tag.full_name || tag.name;
  return label || `Tag #${id}`;
}

const knowledgeTagPickerSelectedIds = computed(() => {
  const fieldKey = knowledgeTagPickerFieldKey.value;
  if (!fieldKey) return [];
  const id = selectedKnowledgeTagId(fieldKey);
  return id ? [id] : [];
});

async function openKnowledgeTagPicker(fieldKey: string) {
  knowledgeTagPickerFieldKey.value = fieldKey;
  knowledgeTagPickerOpen.value = true;
  await loadKnowledgeTags();
}

function selectKnowledgeTag(tagId: number) {
  const fieldKey = knowledgeTagPickerFieldKey.value;
  if (!fieldKey) return;
  (form.config as any)[fieldKey] = tagId;
  clearConfigFieldErrors(fieldKey);
  knowledgeTagPickerOpen.value = false;
}

function clearKnowledgeTag(fieldKey: string) {
  delete (form.config as any)[fieldKey];
  clearConfigFieldErrors(fieldKey);
}

type BotOption = {
  id: number;
  name: string;
  image: ImageAsset | null;
  shared_incoming?: boolean;
  shared_outgoing?: boolean;
  created_at: string | null;
  updated_at: string | null;
  sort_activity_at: string | null;
};

function parseBotOption(resource: JsonApiResource): BotOption | null {
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const name = String(attrs.name || '').trim();
  if (!name) return null;
  return {
    id,
    name,
    image: parseImageAsset(attrs.image),
    shared_incoming: typeof attrs.shared_incoming === 'boolean' ? attrs.shared_incoming : undefined,
    shared_outgoing: typeof attrs.shared_outgoing === 'boolean' ? attrs.shared_outgoing : undefined,
    created_at: typeof attrs.created_at === 'string' ? attrs.created_at : null,
    updated_at: typeof attrs.updated_at === 'string' ? attrs.updated_at : null,
    sort_activity_at: typeof attrs.sort_activity_at === 'string' ? attrs.sort_activity_at : null,
  };
}

const botPickerOpen = ref(false);
const botPickerFieldKey = ref<string | null>(null);
const botPickerValue = ref<number | string | ''>('');
const botsQueryEnabled = ref(false);

const botsQuery = useQuery<BotOption[]>({
  queryKey: serverStateKeys.reference('bots', 'tool-selector'),
  enabled: botsQueryEnabled,
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('fields[bots]', 'name,image,shared_incoming,shared_outgoing,sort_activity_at');
    const payload = await jsonApiList('/api/ash/bots', params, { signal });
    return (payload.data || [])
      .map(parseBotOption)
      .filter((bot): bot is BotOption => Boolean(bot));
  },
});

const bots = computed(() => botsQuery.data.value ?? []);
const botsError = computed(() => {
  if (!botsQueryEnabled.value) return null;
  if (botsQuery.data.value || !botsQuery.error.value) return null;
  return botsQuery.error.value instanceof Error ? botsQuery.error.value.message : 'Failed to load bots.';
});

async function loadBots() {
  const shouldRetry = botsQueryEnabled.value && botsQuery.isError.value;
  botsQueryEnabled.value = true;
  if (shouldRetry) {
    await botsQuery.refetch({ cancelRefetch: false });
  }
}

function selectedBotId(fieldKey: string): number | null {
  return toIntId((form.config as any)[fieldKey] as any) ?? null;
}

function selectedBotLabel(fieldKey: string): string {
  const id = selectedBotId(fieldKey);
  if (!id) return translate('No bot selected');

  const bot = bots.value.find((item) => item.id === id);
  return bot?.name || `Bot #${id}`;
}

const botPickerOptions = computed(() => bots.value.map((bot) => ({ ...bot })));

async function openBotPicker(fieldKey: string) {
  botPickerFieldKey.value = fieldKey;
  botPickerValue.value = selectedBotId(fieldKey) ?? '';
  botPickerOpen.value = true;
  await loadBots();
}

function closeBotPicker() {
  botPickerOpen.value = false;
}

function selectBot(value: number | string | '') {
  const fieldKey = botPickerFieldKey.value;
  botPickerOpen.value = false;
  if (!fieldKey) return;

  const id = toIntId(value as any);
  if (id) {
    (form.config as any)[fieldKey] = id;
  } else {
    delete (form.config as any)[fieldKey];
  }
  clearConfigFieldErrors(fieldKey);
}

function clearBot(fieldKey: string) {
  delete (form.config as any)[fieldKey];
  clearConfigFieldErrors(fieldKey);
}

const configFields = computed<SchemaField[]>(() => {
  const schema = currentToolType.value?.config_schema;
  const props =
    schema && typeof schema === 'object' && !Array.isArray(schema)
      ? (schema.properties as Record<string, unknown> | undefined)
      : undefined;

  if (!props || typeof props !== 'object' || Array.isArray(props)) return [];

  return Object.entries(props)
    .map(([key, raw]) => ({
      key: String(key),
      schema: (raw && typeof raw === 'object' ? raw : {}) as JsonSchema,
    }))
    .filter((f) => Boolean(f.key.trim()))
    .filter((f) => configWidget(f.schema) !== 'hidden')
    .sort(compareSchemaFields);
});

const llmConfigurationsQuery = useQuery({
  queryKey: serverStateKeys.reference('llm-configurations', 'tool-selector'),
  enabled: computed(() =>
    configFields.value.some((field) => configWidget(field.schema) === 'llm-configuration-select')
  ),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams({
      sort: 'model_name',
      'fields[llm-configurations]': 'model_name,note,enabled',
    });
    const payload = await jsonApiList('/api/ash/llm-configurations', params, { signal });
    return (payload.data || []).flatMap((resource) => {
      const id = toIntId(resource.id);
      if (!id) return [];
      const attrs = resource.attributes || {};
      const model = String(attrs.model_name || '').trim();
      const note = String(attrs.note || '').trim();
      const label = model && note ? `${model} (${note})` : model || note || translate('Configuration #{id}', { id });
      return [{ id, label, enabled: attrs.enabled === true }];
    });
  },
});
const llmConfigurations = computed(() => llmConfigurationsQuery.data.value ?? []);

function selectedLlmConfigurationId(fieldKey: string) {
  const value = form.config[fieldKey];
  const id = typeof value === 'number' || typeof value === 'string' ? toIntId(value) : null;
  return id && Number.isInteger(id) && id > 0 ? id : null;
}

function selectLlmConfiguration(fieldKey: string, event: Event) {
  const id = toIntId((event.target as HTMLSelectElement).value);
  if (id) {
    form.config[fieldKey] = id;
  } else {
    delete form.config[fieldKey];
  }
  clearConfigFieldErrors(fieldKey);
}

watch(
  () =>
    configFields.value
      .filter((field) => configWidget(field.schema) === 'knowledge-tag-select')
      .map((field) => selectedKnowledgeTagId(field.key))
      .filter((id): id is number => typeof id === 'number'),
  (ids) => {
    if (!ids.length || sharedReadonly.value) return;
    void loadKnowledgeTags();
  },
  { immediate: true }
);

watch(
  () =>
    configFields.value
      .filter((field) => configWidget(field.schema) === 'bot-select')
      .map((field) => selectedBotId(field.key))
      .filter((id): id is number => typeof id === 'number'),
  (ids) => {
    if (!ids.length) return;
    void loadBots();
  },
  { immediate: true }
);

const secretsFields = computed<SchemaField[]>(() => {
  const schema = currentToolType.value?.secrets_schema;
  const props =
    schema && typeof schema === 'object' && !Array.isArray(schema)
      ? (schema.properties as Record<string, unknown> | undefined)
      : undefined;

  if (!props || typeof props !== 'object' || Array.isArray(props)) return [];

  return Object.entries(props)
    .map(([key, raw]) => ({
      key: String(key),
      schema: (raw && typeof raw === 'object' ? raw : {}) as JsonSchema,
    }))
    .filter((f) => Boolean(f.key.trim()))
    .filter((f) => configWidget(f.schema) !== 'hidden')
    .sort(compareSchemaFields);
});

const requiredConfigKeys = computed(() => {
  const schema = currentToolType.value?.config_schema;
  const required = Array.isArray(schema?.required) ? schema.required : [];
  return new Set(required.map((value) => String(value || '').trim()).filter(Boolean));
});

function isConfigFieldRequired(fieldKey: string): boolean {
  return requiredConfigKeys.value.has(String(fieldKey || '').trim());
}

const hasAuthToggle = computed(() => {
  const keys = new Set(secretsFields.value.map((f) => f.key));
  return keys.has('password') && keys.has('private_key') && keys.size === 2;
});

const authMethod = ref<'password' | 'private_key'>('password');
const authMethodTouched = ref(false);

const visibleSecretsFields = computed(() => {
  if (isWebSearch.value) {
    const providers = Array.isArray(form.config.providers) ? form.config.providers : ['brave'];
    return secretsFields.value.filter((field) => providers.some((provider) => field.key === `${provider}_api_key`));
  }
  if (!hasAuthToggle.value) return secretsFields.value;
  return secretsFields.value.filter((f) => f.key === authMethod.value);
});

function configErrorKeys(fieldKey: string): string[] {
  const key = String(fieldKey || '').trim();
  if (!key) return [];
  const paths = [`config/${key}`, `config.${key}`, key];
  const nested = Object.keys(errors.fieldErrors.value).filter((errorKey) =>
    paths.some((path) => errorKey.startsWith(`${path}/`) || errorKey.startsWith(`${path}.`))
  );
  return [...paths, ...nested];
}

function configFieldHasError(fieldKey: string): boolean {
  return configErrorKeys(fieldKey).some((k) => errors.hasField(k));
}

function configFieldErrorMessage(fieldKey: string): string {
  for (const k of configErrorKeys(fieldKey)) {
    if (errors.hasField(k)) return errors.messageFor(k);
  }
  return '';
}

function clearConfigFieldErrors(fieldKey: string) {
  for (const k of configErrorKeys(fieldKey)) errors.clearField(k);
  errors.clearField('config');
}

function requiredConfigValuePresent(value: unknown): boolean {
  if (typeof value === 'string') return value.trim() !== '';
  if (typeof value === 'number') return Number.isFinite(value);
  if (typeof value === 'boolean') return true;
  if (Array.isArray(value)) return value.length > 0;
  if (value && typeof value === 'object') return true;
  return false;
}

function validateRequiredConfigFields(): boolean {
  let valid = true;

  for (const field of configFields.value) {
    if (!isConfigFieldRequired(field.key)) continue;
    clearConfigFieldErrors(field.key);

    if (requiredConfigValuePresent((form.config as any)[field.key])) continue;

    errors.setField(`config/${field.key}`, translate('{field} is required.', { field: fieldLabel(field.key, field.schema) }));
    valid = false;
  }

  if (!valid) toolTab.value = 'settings';
  return valid;
}

function isSecretPresent(secretKey: string): boolean {
  const key = String(secretKey || '').trim();
  if (!key) return false;
  return (form.secrets_present || []).includes(key);
}

function isOutletTokenField(secretKey: string): boolean {
  return String(form.type || '').trim() === 'outlet' && String(secretKey || '').trim() === 'token';
}

function outletTokenHasDraft(secretKey: string): boolean {
  const key = String(secretKey || '').trim();
  if (!key) return false;
  return String((form.secrets_patch as any)[key] || '').trim() !== '';
}

function outletTokenButtonText(secretKey: string): string {
  return isSecretPresent(secretKey) || outletTokenHasDraft(secretKey) ? 'Regenerate and copy' : 'Generate and copy';
}

function generateOutletToken(): string {
  const bytes = new Uint8Array(32);
  window.crypto.getRandomValues(bytes);

  let binary = '';
  for (const byte of bytes) {
    binary += String.fromCharCode(byte);
  }

  return window
    .btoa(binary)
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/g, '');
}

async function generateAndCopyOutletToken(secretKey: string) {
  const key = String(secretKey || '').trim();
  if (!key) return;

  const token = generateOutletToken();
  (form.secrets_patch as any)[key] = token;
  (form.secrets_clear as any)[key] = false;
  errors.clearField('secrets');

  await copyTextWithFallback(token, { promptLabel: translate('Copy the outlet token manually:') });
}

function handleSecretInput(secretKey: string) {
  const key = String(secretKey || '').trim();
  if (!key) return;
  (form.secrets_clear as any)[key] = false;
  errors.clearField('secrets');
}

function markSecretForClear(secretKey: string) {
  const key = String(secretKey || '').trim();
  if (!key) return;
  (form.secrets_clear as any)[key] = true;
  (form.secrets_patch as any)[key] = '';
  errors.clearField('secrets');
}

watch(
  [() => hasAuthToggle.value, () => form.secrets_present],
  ([hasToggle]) => {
    if (!hasToggle) return;
    authMethod.value = isSecretPresent('private_key') ? 'private_key' : 'password';
    authMethodTouched.value = false;
  },
  { immediate: true }
);

watch(
  () => authMethod.value,
  (method, prev) => {
    if (!hasAuthToggle.value) return;
    if (method === prev) return;
    if (!authMethodTouched.value) return;

    const selected = method;
    const other = method === 'password' ? 'private_key' : 'password';

    (form.secrets_clear as any)[selected] = false;

    if (isSecretPresent(other)) {
      markSecretForClear(other);
    } else {
      (form.secrets_patch as any)[other] = '';
      (form.secrets_clear as any)[other] = false;
    }
  }
);

watch(
  () => errors.fieldErrors.value,
  (fieldErrors) => {
    if (fieldErrors.description?.length) toolTab.value = 'description';
    else if (isLua.value && (fieldErrors.config?.length || configFieldHasError('source') || configFieldHasError('manifest'))) {
      toolTab.value = 'settings';
    }
  }
);

function secretWidget(secretKey: string, schema: JsonSchema): 'textarea' | 'password' {
  const key = String(secretKey || '').trim();
  const xUi = schema['x-ui'];
  if (xUi && typeof xUi === 'object') {
    const widget = (xUi as any).widget;
    if (widget === 'textarea') return 'textarea';
  }
  if (key.includes('private_key')) return 'textarea';
  return 'password';
}

function secretPlaceholder(secretKey: string, schema: JsonSchema): string {
  const xUi = schema['x-ui'];
  if (xUi && typeof xUi === 'object') {
    const placeholder = (xUi as any).placeholder;
    if (typeof placeholder === 'string') return placeholder;
  }

  const key = String(secretKey || '').trim();
  if (key.includes('private_key')) return '-----BEGIN OPENSSH PRIVATE KEY-----';
  return '';
}

function mergeConfigDefaults(toolType: string, config: Record<string, unknown>): Record<string, unknown> {
  const meta = toolTypesByType.value[String(toolType || '').trim()];
  const defaults = meta ? normalizeObject(meta.default_config) : {};
  const current = normalizeObject(config);
  return { ...defaults, ...current };
}

function syncDefaultsForFormAndBase() {
  const formType = String(form.type || '').trim();
  const baseType = String((editor.base.value as any)?.type || '').trim();

  if (formType) {
    form.config = mergeConfigDefaults(formType, normalizeObject(form.config));
  }

  if (baseType) {
    (editor.base.value as any).config = mergeConfigDefaults(
      baseType,
      normalizeObject((editor.base.value as any).config)
    );
  }
}

const discovering = ref(false);
const discoverStats = ref<{ created: number; updated: number; deleted: number; total: number } | null>(null);

const discoverStatsText = computed(() => {
  const stats = discoverStats.value;
  if (!stats) return '';
  return `Discovery sync: total=${stats.total}, created=${stats.created}, updated=${stats.updated}, deleted=${stats.deleted}.`;
});

function formatJson(value: unknown): string {
  try {
    return JSON.stringify(value, null, 2);
  } catch {
    return String(value);
  }
}

function parseFunctionRow(resource: JsonApiResource): ToolFunctionRow | null {
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const name = String(attrs.name || '').trim();

  return {
    id,
    key: `stored:${id}`,
    name,
    description: String(attrs.description || '').trim(),
    enabled: Boolean(attrs.enabled),
    safe_to_interrupt: attrs.safe_to_interrupt === true,
    parameters_schema: attrs.parameters_schema,
    discovered_at: String(attrs.discovered_at || '').trim(),
    readonly: false,
    fixed: false,
    background: attrs.execution_mode === 'background',
  };
}

const functionsLoading = ref(false);
const functionsError = ref<string | null>(null);
const functions = ref<ToolFunctionRow[]>([]);
const persistedFunctionRows = ref<ToolFunctionRow[]>([]);
const savingFunctionIds = ref(new Set<string>());
const openFunctionSchemaKeys = ref(new Set<string>());
const needsFunctionDiscovery = computed(
  () =>
    loaded.value &&
    !isNew.value &&
    supportsDiscovery.value &&
    !discovering.value &&
    !functionsLoading.value &&
    !functionsError.value &&
    functions.value.length === 0
);

function isFunctionSchemaOpen(functionKey: string): boolean {
  return openFunctionSchemaKeys.value.has(functionKey);
}

function handleFunctionSchemaToggle(functionKey: string, event: Event) {
  const target = event.currentTarget;
  if (!(target instanceof HTMLDetailsElement)) return;

  const next = new Set(openFunctionSchemaKeys.value);
  const opened = target.open;
  if (opened) {
    next.add(functionKey);
  } else {
    next.delete(functionKey);
  }
  openFunctionSchemaKeys.value = next;
  if (opened) void highlightFunctionSchemaBlocks();
}

async function highlightFunctionSchemaBlocks() {
  await nextTick();
  const root = toolEditorRoot.value;
  if (!root) return;
  await highlightCodeBlocks(root, { highlightedAttr: 'data-tool-schema-highlighted' });
}

watch(
  () => functions.value.map((fn) => fn.key),
  (keys) => {
    const allowed = new Set(keys);
    const next = new Set([...openFunctionSchemaKeys.value].filter((key) => allowed.has(key)));
    if (next.size !== openFunctionSchemaKeys.value.size) openFunctionSchemaKeys.value = next;
  }
);

function setFixedFunctions() {
  const manifest = normalizeObject(form.config.manifest);
  const fixed = isLua.value
    ? (Array.isArray(manifest.functions) ? manifest.functions : []).map((entry) => {
        const fn = normalizeObject(entry);
        return {
          name: typeof fn.name === 'string' ? fn.name : '',
          description: typeof fn.description === 'string' ? fn.description : '',
          parameters_schema: fn.input_schema,
          enabled: true,
          safe_to_interrupt: false,
          is_background_function: false,
        };
      })
    : currentToolType.value?.fixed_functions || [];
  const overrides = new Map(persistedFunctionRows.value.map((fn) => [fn.name, fn]));

  functions.value = (fixed || []).map((fn, index) => ({
    id: overrides.get(String(fn.name || '').trim())?.id ?? null,
    key: `fixed:${String(fn.name || '').trim() || index}`,
    name: String(fn.name || '').trim(),
    description: String(fn.description || '').trim(),
    enabled: overrides.get(String(fn.name || '').trim())?.enabled ?? Boolean(fn.enabled),
    safe_to_interrupt: fn.safe_to_interrupt === true,
    parameters_schema: fn.parameters_schema,
    discovered_at: overrides.get(String(fn.name || '').trim())?.discovered_at ?? '',
    readonly: isLua.value,
    fixed: true,
    background: fn.is_background_function === true,
  }));
  functionsError.value = null;
  functionsLoading.value = false;
}

watch(
  () => form.config.manifest,
  () => {
    if (isLua.value) setFixedFunctions();
  }
);

function applyToolDocument(payload: JsonApiSingleResponse) {
  const includedIndex = createJsonApiIncludedIndex(payload.included);
  const root = payload.data;
  persistedFunctionRows.value = relatedResources(root, 'functions', includedIndex)
    .map(parseFunctionRow)
    .filter((row): row is ToolFunctionRow => Boolean(row));

  if (functionsMode.value === 'fixed') {
    setFixedFunctions();
    return;
  }

  functions.value = persistedFunctionRows.value;
  functionsError.value = null;
  functionsLoading.value = false;
}

watch(
  () => [editor.numericId.value, form.type, isNew.value] as const,
  (current, previous) => {
    const [toolId, toolType, isNewRoute] = current;
    const [prevToolId, prevToolType, prevIsNewRoute] = previous || [];

    const recordChanged = toolId !== prevToolId || isNewRoute !== prevIsNewRoute;
    const newToolTypeChanged = isNewRoute && toolType !== prevToolType;

    if (!recordChanged && !newToolTypeChanged) return;

    if (newToolTypeChanged && toolType === 'lua') {
      form.config = { ...normalizeObject(currentToolType.value?.default_config) };
      form.open_header_rows = [];
      form.secret_header_rows = [];
    }
    syncDefaultsForFormAndBase();
    discoverStats.value = null;
    functions.value = [];
    persistedFunctionRows.value = [];
    form.secrets_patch = {};
    form.secrets_clear = {};
    form.removed_secret_header_names = [];
    openHeadersError.value = null;
    secretHeadersError.value = null;
    authMethodTouched.value = false;
    configError.value = null;
    resetConfigText();

    if (functionsMode.value === 'fixed') {
      setFixedFunctions();
      return;
    }

    if (!editor.numericId.value) {
      functions.value = [];
    }

    functionsError.value = null;
    functionsLoading.value = false;
  },
  { immediate: true }
);

async function runDiscover(toolId = editor.numericId.value) {
  if (!toolId) return;
  if (!supportsDiscovery.value) return;
  if (discovering.value) return;

  discovering.value = true;
  discoverStats.value = null;
  const recordId = editor.numericId.value;

  try {
    const payload = await api.post<{
      tool_instance_id: number;
      created: number;
      updated: number;
      deleted: number;
      total: number;
      functions: Array<{ id: number }>;
    }>(`/api/bff/tools/${toolId}/discover`, {});

    if (editor.numericId.value !== recordId) return;

    discoverStats.value = {
      created: Number(payload.created || 0),
      updated: Number(payload.updated || 0),
      deleted: Number(payload.deleted || 0),
      total: Number(payload.total || 0),
    };

    await serverStateQueryClient.invalidateQueries({
      queryKey: serverStateKeys.detail('tool-instances', toolId, 'editor-document'),
      exact: true,
    });
  } catch (e) {
    console.error(e);
    if (editor.numericId.value !== recordId) return;
    const message =
      isHttpError(e) && e.bodyJson && typeof (e.bodyJson as any)?.error === 'string'
        ? String((e.bodyJson as any).error)
        : e instanceof Error
          ? e.message
          : 'Discovery failed.';

    form.last_discovery_error = message;
  } finally {
    discovering.value = false;
  }
}

async function toggleFunction(fn: ToolFunctionRow, event: Event) {
  const target = event.target as HTMLInputElement | null;
  if (!target) return;
  const nextEnabled = Boolean(target.checked);

  if (savingFunctionIds.value.has(fn.key)) return;
  savingFunctionIds.value = new Set([...savingFunctionIds.value, fn.key]);

  try {
    const payload = fn.fixed
      ? await api.patch<{ id?: number; enabled?: boolean; discovered_at?: string }>(
          `/api/bff/tools/${editor.numericId.value}/fixed-functions/${encodeURIComponent(fn.name)}`,
          {
            enabled: nextEnabled,
          }
        )
      : await api.patch<{ id?: number; enabled?: boolean; discovered_at?: string }>(`/api/bff/tool-functions/${fn.id}`, {
          enabled: nextEnabled,
        });

    const persistedEnabled = typeof payload?.enabled === 'boolean' ? payload.enabled : nextEnabled;
    functions.value = functions.value.map((row) =>
      row.key === fn.key
        ? {
            ...row,
            id: typeof payload?.id === 'number' ? payload.id : row.id,
            enabled: persistedEnabled,
            discovered_at: typeof payload?.discovered_at === 'string' ? payload.discovered_at : row.discovered_at,
          }
        : row
    );
    persistedFunctionRows.value = functions.value
      .filter((row) => typeof row.id === 'number')
      .map((row) => ({ ...row, fixed: false, key: `stored:${row.id}` }));
  } catch (e) {
    console.error(e);
    alert('Failed to update function.');
  } finally {
    const next = new Set(savingFunctionIds.value);
    next.delete(fn.key);
    savingFunctionIds.value = next;
  }
}

async function toggleFunctionInterruption(fn: ToolFunctionRow, event: Event) {
  const target = event.target as HTMLInputElement | null;
  if (!target) return;
  if (sharedReadonly.value || fn.fixed || fn.background || !fn.id || savingFunctionIds.value.has(fn.key)) {
    target.checked = fn.safe_to_interrupt;
    return;
  }

  const nextSafe = target.checked;
  const recordId = editor.numericId.value;
  savingFunctionIds.value = new Set([...savingFunctionIds.value, fn.key]);
  try {
    const payload = await api.patch<{ safe_to_interrupt: boolean }>(
      `/api/bff/tool-functions/${fn.id}`,
      { safe_to_interrupt: nextSafe }
    );
    if (editor.numericId.value !== recordId) return;
    const persistedSafe = payload.safe_to_interrupt === true;
    functions.value = functions.value.map((row) =>
      row.key === fn.key ? { ...row, safe_to_interrupt: persistedSafe } : row
    );
    persistedFunctionRows.value = persistedFunctionRows.value.map((row) =>
      row.id === fn.id ? { ...row, safe_to_interrupt: persistedSafe } : row
    );
    target.checked = persistedSafe;
  } catch (error) {
    if (editor.numericId.value !== recordId) return;
    console.error(error);
    target.checked = fn.safe_to_interrupt;
    alert(translate('Failed to update interruption policy.'));
  } finally {
    const next = new Set(savingFunctionIds.value);
    next.delete(fn.key);
    savingFunctionIds.value = next;
  }
}

const saveWithValidation = async () => {
  if (busy.value || discovering.value || sharedReadonly.value) return;

  if (isLua.value && luaManifestError.value) {
    toolTab.value = 'settings';
    return;
  }

  if (configError.value) {
    alert('Fix JSON errors before saving.');
    return;
  }

  if (!validateRequiredConfigFields()) return;
  if (!validateMcpHeaders()) return;

  syncMcpHeaderConfig();

  const shouldSyncSecrets = managedSecrets.loaded.value && managedSecretsDirty.value;
  const saved = await editor.save();
  if (!saved) return;

  try {
    if (shouldSyncSecrets) {
      const toolId = editor.numericId.value;
      if (!toolId) throw new Error('Saved tool instance id is missing.');
      await managedSecrets.sync(toolId);
    }
  } catch (error) {
    console.error(error);
    toolTab.value = 'secrets';
    alert(getApiErrorMessage(error, translate('Failed to save secret changes.')));
    return;
  }

  await editor.reloadRemoteDocument();
  editor.base.value = JSON.parse(JSON.stringify(form)) as ToolInstanceForm;
  resetConfigText();
};

watch(
  () => editor.loading.value,
  (isLoading, wasLoading) => {
    if (!wasLoading || isLoading) return;
    syncDefaultsForFormAndBase();
    resetConfigText();
  }
);

watch(
  () => toolTypes.value,
  () => {
    if (!dirty.value && !configError.value) {
      syncDefaultsForFormAndBase();
      resetConfigText();
    }

    if (functionsMode.value === 'fixed') {
      setFixedFunctions();
    }
  }
);

</script>

<style scoped>
.mcp-headers-field {
  gap: 6px;
}

.mcp-headers-editor {
  display: grid;
  gap: 8px;
  padding: 10px;
  border: 1px solid var(--color-border);
  border-radius: 8px;
}

.mcp-header-row {
  display: grid;
  grid-template-columns: minmax(160px, 0.8fr) minmax(220px, 1.2fr) auto;
  gap: 8px;
  align-items: center;
}

.mcp-secret-value {
  display: flex;
  gap: 8px;
  align-items: center;
  min-width: 0;
}

.mcp-add-header {
  justify-self: start;
}

.field-label-text {
  display: inline-flex;
  gap: 3px;
  align-items: baseline;
}

@media (max-width: 720px) {
  .mcp-header-row {
    grid-template-columns: 1fr;
  }

  .mcp-header-row > button {
    justify-self: start;
  }
}

.tool-type-field {
  color: var(--color-text-muted);
  font-size: 0.9rem;
}

.tool-type-field__label {
  margin-bottom: 2px;
}

.field-error :deep(.tool-type-select__trigger) {
  border-color: var(--color-danger);
  box-shadow: 0 0 0 1px color-mix(in srgb, var(--color-danger) 22%, transparent);
}

.required-marker {
  color: var(--color-danger);
  font-weight: 700;
}

.share-banner {
  display: flex;
  gap: 8px;
  align-items: center;
  border-color: var(--color-info-border);
  background: var(--color-info-bg);
}

.tool-tab-indicator {
  display: inline-block;
  width: 6px;
  height: 6px;
  margin-left: 6px;
  border-radius: 50%;
  background: currentColor;
  vertical-align: middle;
}

.tool-type-summary {
  display: flex;
  align-items: center;
  gap: 8px;
  min-width: 0;
  margin-top: 4px;
}

.tool-type-summary > span:last-child {
  min-width: 0;
}

.tool-discover-button {
  width: auto;
  min-width: 32px;
  height: 32px;
  gap: 6px;
  padding: 0 9px;
  border-radius: 8px;
}

.tool-discover-button .icon-button__label {
  display: inline-block;
}

.tool-discover-button :deep(.svg-icon) {
  stroke-width: 1.35;
}

.tool-discovery-warning {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  margin-right: 4px;
  color: var(--color-danger);
  font-size: 1rem;
  font-weight: 800;
  line-height: 1;
}

.tool-discover-button .tool-discovery-warning {
  margin-right: 0;
}

.tool-function-schema-code {
  max-height: clamp(160px, calc(var(--app-vh, 1vh) * 32), 340px);
  margin-top: 8px;
  overflow: auto;
}
</style>
