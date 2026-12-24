# Changelog

## 1.0.2 - 2026-12-23

- Views, procedures and functions created from the combined scripts no longer store the script's comment lines in their definition.
- Added offline tests, and a test that rebuilds a database on a real SQL Server from the exported scripts.

## 1.0.1 - 2026-12-23

- The header no longer covers the top of Step 1 and the activity log.
- Buttons that are turned off are readable.
- The window opens inside the screen, above the taskbar.

## 1.0.0 - 2026-12-23 - First public version

### Fixed: generated SQL
- Columns that use your own alias types are written as `[schema].[type]`, without a `COLLATE` clause that SQL Server rejects.
- Dynamic data masking is kept. Before, a masked column was scripted without its mask.
- Temporal tables keep their period columns and have system versioning turned on again.
- Table and view triggers are exported, including their disabled state.
- `IGNORE_DUP_KEY` and disabled indexes are kept.
- Indexes are created before foreign keys, so a foreign key that relies on a unique index works.
- Views, procedures and functions created with `ANSI_NULLS` or `QUOTED_IDENTIFIER` off are scripted with those settings.
- A missing definition (for example without `VIEW DEFINITION` permission) now fails that object instead of writing broken SQL.
- Always Encrypted columns are flagged with a warning comment instead of losing encryption silently.

### Fixed: files
- Combined scripts contain only the objects from the current run. Before, they also picked up older files in the folder, including files from other databases.
- Combined table scripts add all foreign keys after all tables, so table order no longer breaks them.
- Two objects that map to the same file name no longer overwrite each other.
- Names that differ only by case, or that contain dots, are no longer mixed up.
- Closing the window no longer replaces your remembered output folder with the default one.

### Fixed: sign-in, privacy and interface
- Sign-in no longer leaves your saved Azure PowerShell configuration changed if it fails.
- Diagnostics no longer write token claims, account names, object IDs or a PowerShell transcript.
- The subscription and server lists are locked while databases load.

### Changed
- Optional `-TenantId` parameter; the default is your own default tenant.
- The default output folder is `DatabaseContext` inside your Documents folder.
- Neutral colour scheme.
