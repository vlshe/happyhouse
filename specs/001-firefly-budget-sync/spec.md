# Feature Specification: Firefly III and Shared Budget Sync

**Feature Branch**: `feat/firefly-deployment`  
**Created**: 2026-12-17  
**Status**: Draft  
**Input**: Add Firefly III and a shared budget destination model. Preserve Actual Budget synchronization and sync finance transactions one-way to Firefly III.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Review finance history in Firefly III (Priority: P1)

The owner uses Firefly III to review the available finance history for configured bank accounts. The initial sync includes all eligible historical transactions, not only new transactions.

**Why this priority**: A complete transaction history gives the owner a usable financial view without manual re-entry.

**Independent Test**: Configure a Firefly III destination for an account with historical transactions. Run a sync against a real Firefly III API and compare the destination with the source.

**Acceptance Scenarios**:

1. **Given** a configured account with transactions from several dates, **When** the first sync succeeds, **Then** every eligible transaction appears once in Firefly III, regardless of age.
2. **Given** source rows with `pending` values `true`, `false`, and `null`, **When** the sync runs, **Then** it excludes the `true` row and includes the other two rows.
3. **Given** two source rows that represent opposite sides of a transfer, **When** both rows are eligible, **Then** each row appears as a separate transaction in its configured destination.
4. **Given** an account with no Firefly III destination, **When** the sync runs, **Then** it does not create transactions for that account in Firefly III.

5. **Given** an unauthenticated visitor, **When** the visitor opens Firefly III, **Then** the visitor cannot access the owner's financial data.
6. **Given** Firefly III has stored transaction data, **When** the application restarts, **Then** the stored data remains available to the owner.

### User Story 2 - Preserve existing Actual Budget sync (Priority: P1)

The owner keeps the existing Actual Budget destinations and sync progress while adding Firefly III. Each destination tracks its own sync outcome.

**Why this priority**: The new destination must not interrupt the existing budget workflow or cause a historical reimport.

**Independent Test**: Start with existing Actual Budget mappings and sync records. Adopt the shared destination model and verify the mappings, progress, and next sync against Actual Budget.

**Acceptance Scenarios**:

1. **Given** existing Actual Budget destinations and acknowledged transactions, **When** the shared model is adopted, **Then** all mappings and acknowledged progress remain effective without duplicate imports.
2. **Given** an account mapped to multiple Actual Budget destinations, **When** a transaction changes, **Then** each affected destination receives the update under the existing Actual Budget behavior.
3. **Given** both Actual Budget and Firefly III destinations, **When** one destination fails, **Then** the other can make progress and the failed destination remains eligible for retry.
4. **Given** an Actual Budget source row with `pending=true`, **When** the Actual Budget sync runs, **Then** existing Actual Budget handling remains unchanged.

### User Story 3 - Keep user decisions and source changes separate (Priority: P1)

The owner changes budgets and categories in Firefly III without automatic changes to existing transactions. The owner reviews bank corrections manually.

**Why this priority**: Manual review prevents an automatic update from deleting a concurrent split.

**Independent Test**: Sync a transaction, assign a budget and category in Firefly III, change its source bank fields, and sync again.

**Acceptance Scenarios**:

1. **Given** a previously synced transaction, **When** its bank-provided fields change, **Then** the sync flags it for manual review and leaves Firefly III unchanged.
2. **Given** a user changes a transaction, budget, or category in Firefly III, **When** the sync runs, **Then** it does not write that change to the finance source or to Actual Budget.
3. **Given** a source transaction is removed or a destination mapping is removed, **When** the sync runs, **Then** it does not delete the corresponding Firefly III transaction or user-created data.
4. **Given** a previously synced transaction changes to `pending=true`, **When** the sync runs, **Then** it does not delete or update the Firefly III transaction while the source row is excluded.
5. **Given** a user deletes a synced Firefly III transaction, **When** the sync runs, **Then** it does not recreate the transaction.

### User Story 4 - Recover safely from interruptions and overlapping runs (Priority: P1)

The owner can recover or quarantine interrupted syncs without duplicate transactions or lost correction flags.

**Why this priority**: Reliable recovery protects financial history when a destination or connection fails.

**Independent Test**: Interrupt a destination write, change a source row during a sync, and start overlapping runs. Verify safe recovery or quarantine for each uncertain write.

**Acceptance Scenarios**:

1. **Given** a destination accepts a transaction but the sync loses the response, **When** recovery examines the attempt, **Then** it preserves the remote identity or quarantines the attempt without another create.
2. **Given** a source transaction changes while an older version is being synced, **When** that sync finishes, **Then** the newer version remains flagged for manual review.
3. **Given** two overlapping runs for the same destination and source transaction, **When** both runs finish or retry, **Then** the destination has at most one transaction.
4. **Given** a failed or partially successful destination operation, **When** the next sync runs, **Then** only confirmed current versions are treated as complete. Uncertain writes remain quarantined until safe recovery.
5. **Given** a non-production integration environment, **When** the verification runs against the Firefly III API and the Actual Budget integration, **Then** it checks creation, manual-review flags, retries, overlap, and existing Actual Budget progress.
6. **Given** the feature configuration, **When** the owner reviews it, **Then** runtime secrets use the established secret management and tracked files contain no real credentials, domains, or project identifiers.

### Edge Cases

- A row changes from `pending=true` to `false` or `null`: the next successful Firefly III sync includes it.
- A row changes from `false` or `null` to `true`: an existing Firefly III transaction remains untouched while the row is excluded.
- A user deletes a previously synced Firefly III transaction: the sync does not automatically recreate it or delete other data.
- A source row changes during a destination request: the older result cannot mark the newer source version complete. A confirmed Firefly III create leaves the correction flagged for manual review.
- A destination response is lost or a run stops after a write: the attempt remains quarantined until safe recovery can prevent duplicates.
- Two source rows have identical dates and amounts: they remain distinct when their source identities differ.
- An account maps to more than one destination: each mapping has independent progress and failure recovery.
- A destination is unavailable, a mapping is invalid, or a destination rejects a transaction: the owner can identify the failed destination and retry without exposing credentials or transaction details in diagnostics.
- An eligible source value cannot be represented faithfully in Firefly III: do not silently alter it or mark the row complete; report the failure for correction.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: The feature MUST provide Firefly III as a budget destination for the owner, with persistent application data and authenticated access.
- **FR-002**: The finance source MUST remain authoritative for bank transaction data. Firefly III changes MUST NOT write back to finance or propagate to Actual Budget.
- **FR-003**: The feature MUST support a shared destination model that associates one finance account with one or more explicitly configured Actual Budget or Firefly III destinations.
- **FR-004**: Each source transaction and destination mapping MUST have independent sync progress and failure state.
- **FR-005**: Adoption of the shared model MUST preserve every existing Actual Budget mapping, acknowledged sync state, and stable transaction identity. It MUST NOT cause a historical reimport or alter existing Actual Budget sync behavior.
- **FR-006**: A newly configured Firefly III destination MUST receive all available eligible finance history for its mapped account, without an age cutoff.
- **FR-007**: Firefly III sync MUST exclude source rows with `pending=true` and include rows with `pending=false` or `pending=null`. It MUST reconsider excluded rows when their pending value changes.
- **FR-008**: Firefly III sync MUST create a separate destination transaction for each eligible source row and destination mapping. It MUST NOT combine opposite sides of a transfer.
- **FR-009**: Firefly III sync MUST preserve source transaction identity across retries, source updates, and source record adoption. Distinct source identities MUST remain distinct even when other values match.
- **FR-010**: When bank-owned fields change after import, Firefly III sync MUST flag the transaction for manual review. It MUST NOT automatically update the Firefly III transaction.
- **FR-011**: Firefly III sync MUST NOT delete destination transactions, budgets, categories, or other user-created data when source rows, mappings, or eligibility change.
- **FR-012**: The sync MUST NOT automatically recreate a previously synced destination transaction that a user deletes.
- **FR-013**: Firefly III sync MUST serialize conflicting operations for the same source transaction and destination, including overlapping runs and retries. An older source version MUST NOT overwrite a newer version after synchronization settles.
- **FR-014**: Firefly III sync MUST be idempotent across retries, lost responses, interrupted runs, and partial failures. Each eligible source transaction MUST have at most one corresponding transaction per destination mapping.
- **FR-015**: Sync MUST mark only a confirmed destination write of the current source version as complete. Superseded versions with a remote transaction MUST be flagged for manual review. Uncertain writes MUST remain quarantined until safe reconciliation.
- **FR-016**: The feature MUST store delivery state in one shared table. The table MUST represent a reserved delivery, an in-flight delivery, a confirmed delivery, and a manual-review item.
- **FR-017**: The owner MUST be able to identify the affected destination and retry failed synchronization. Diagnostics MUST NOT expose credentials or transaction details.
- **FR-018**: The feature MUST provide integration verification against the actual Firefly III API and the existing Actual Budget integration. The verification MUST cover creation, manual-review flags, retry, overlap, and preservation of Actual Budget progress.
- **FR-019**: The feature MUST use the repository's established secret-management and infrastructure constraints. Tracked configuration MUST contain no real credentials, real domains, or real project identifiers.
- **FR-020**: Sync MUST report an unrepresentable or rejected source value as a failure. It MUST NOT silently change the value or mark the transaction complete.
- **FR-021**: Failure of one destination MUST NOT mark another destination complete or prevent an independent destination from syncing.

### Key Entities *(include if feature involves data)*

- **Finance account**: A source bank account with its currency and identity.
- **Finance transaction**: A source row with a stable identity, account, bank fields, and pending status.
- **Budget destination**: An Actual Budget or Firefly III destination that the owner configures for a finance account.
- **Destination mapping**: The association between a finance account and a destination account. One source account can have multiple mappings.
- **Sync progress**: The delivery state, source version, and destination identity for one transaction and one destination mapping.
- **User-owned budget data**: Budgets and categories that the owner assigns in Firefly III and that source updates must preserve.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: In a test dataset with eligible transactions across multiple dates, 100% of eligible rows appear once per configured Firefly III destination after successful sync, including the oldest row.
- **SC-002**: In a dataset containing all three pending values, 100% of `pending=true` rows are excluded from Firefly III and 100% of `false` and `null` rows are included.
- **SC-003**: After repeated syncs, lost responses, overlapping runs, and recovery, there are zero duplicate destination transactions per source row and mapping.
- **SC-004**: In correction tests, 100% of changed bank fields are flagged for review. No synced Firefly III transaction is updated automatically.
- **SC-005**: In migration tests, 100% of existing Actual Budget mappings and acknowledged progress remain effective, with zero duplicate imports caused by adoption.
- **SC-006**: In failure-isolation tests, every successful destination makes progress. Every failed or superseded version remains eligible or quarantined for safe recovery.
- **SC-007**: In deletion and transfer tests, zero destination records are deleted by sync and 100% of eligible transfer-side rows remain separate.

## Assumptions

- The owner configures each destination account explicitly. Automatic account discovery and matching are out of scope.
- Full history means all eligible transaction rows already available in finance, not a separate bank-history import.
- Firefly III sync runs on a recurring schedule and can be retried by the owner; the exact interval is a later design choice.
- Bank-owned fields are limited to the fields named in FR-010. Firefly III owns budgets, categories, and other user-created data.
- If a previously synced destination transaction is missing, the owner reviews the unresolved mapping before recovery.
- Existing finance ingestion workflows and Actual Budget pending-status behavior remain unchanged.
- Firefly III and Actual Budget are independent destinations. Backward synchronization, automatic transfer matching, and deletion propagation are out of scope.
- Integration verification uses non-production test data and does not require deployment to the live cluster.
