# Azure SQL DDL Exporter

A Windows GUI (PowerShell) that saves the definitions of Azure SQL Database tables, views, stored procedures and functions as `.sql` files. It is for database developers and data engineers who want a readable copy of a schema, for example to keep in source control or to search.

It only reads from the database. Review the scripts before you run them anywhere: they are not a full database backup (see Known limitations).

![The exporter with a sample database: twelve objects ticked and the log of a finished export](docs/screenshots/window.png)

*Sample data.*

## Requirements

- Windows 10 or 11.
- Windows PowerShell 5.1, or PowerShell 7 on Windows.
- PowerShell modules `Az.Accounts`, `Az.Sql` and `SqlServer`.
- An Azure account that can see the SQL server and sign in to the database with Microsoft Entra ID. SQL logins are not supported.
- A server firewall rule that allows your computer's IP address.

## Permissions

- Azure: permission to list the subscription's SQL servers and databases (the built-in **Reader** role is enough for listing).
- Database: your Entra identity must be a database user (or the server's Entra admin) with `VIEW DEFINITION`. For example, run this in the database as an admin:

```sql
CREATE USER [you@contoso.com] FROM EXTERNAL PROVIDER;
GRANT VIEW DEFINITION TO [you@contoso.com];
```

The connection test also tries `master`. A failure there alone does not stop the export.

## Install

1. Press the Windows key, type `PowerShell`, and click **Windows PowerShell**.
2. Paste this line and press Enter. Type `Y` and press Enter if asked about an untrusted repository.

```powershell
Install-Module Az.Accounts, Az.Sql, SqlServer -Scope CurrentUser
```

3. On this repository's page, click the green **Code** button, then **Download ZIP**.
4. In File Explorer, right-click the ZIP, click **Properties**, tick **Unblock** if shown, and click **OK**.
5. Right-click the ZIP, click **Extract All**, and choose a folder you can write to.

## Usage

1. Open the extracted folder in File Explorer, click the address bar, type `powershell` and press Enter.
2. Run:

```powershell
powershell -ExecutionPolicy Bypass -File .\AzureSqlDdlExporter.ps1
```

To sign in to a specific tenant, add `-TenantId contoso.onmicrosoft.com`.

3. Click **Sign in to Azure** and finish the sign-in in the window that opens.
4. Under **Step 2**, open the list and click your subscription. Wait for the servers to load.
5. Under **Step 3**, open the list and click your server. Wait for the databases to load.
6. Under **Step 4**, open the list and click your database.
7. Under **Step 5**, click **Browse**, click the folder to save into, and click **OK**. You must do this even to use the default folder: it is what loads the object list.
8. Under **Step 6**, tick the objects to export. Ticking a schema or a section ticks everything under it. **Select All** and **Clear All** do the whole tree.
9. Under **Step 7**, click **Export Selected DDL**. **Cancel** stops after the current step.
10. When the summary box appears, click **OK** and open the output folder.
11. Click **Close** when you are done.

**Run Connection Diagnostics** (Step 7) tests the connection again if something fails.

On later runs the tool selects your last subscription, server, database and folder after you sign in.

## Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `-TenantId` | empty (your default tenant) | Microsoft Entra tenant ID or domain to sign in to. |

## Output

Inside the folder you choose:

```
Tables\schema.table.sql
Views\schema.view.sql
StoredProcedures\schema.procedure.sql
Functions\schema.function.sql
```

Each folder also gets a combined `_ALL_SELECTED_*.sql` file with the objects from that run. In the combined table file, foreign keys, system versioning and triggers come after all the tables. Characters that Windows does not allow in file names become `_`. If two objects end up with the same name, the second gets `_2`.

A table script contains columns (type, collation, identity, computed, default, masking), primary key, unique constraints, indexes (key order, included columns, filter, columnstore), check constraints, foreign keys, system versioning, triggers, and for elastic query external tables the `CREATE EXTERNAL TABLE` form.

## What it writes on your computer

- **Exports**: the folder you choose. The default is `Documents\DatabaseContext`, which is created at startup. Files with the same name are overwritten without asking.
- **Settings**: `DDLExporter.settings.json` next to the script. It holds the subscription name, server name, database name, output folder path and save time. It holds no password or token. Delete it to forget the selections.
- **Diagnostics**: a new folder per run under `logs\DDLExporter\` next to the script (in your temp folder if that is not writable). Nothing deletes old ones.

| File | Contents |
|---|---|
| `session.log` | Everything in the on-screen log: subscription, server, resource group and database names, object names, folder paths, module and OS versions, error details. |
| `exception_dump.txt` | Error details, only when something fails. |
| `token_info.json` | Whether the token is for Azure SQL, and when it expires. |
| `az_context.json` | Account type, Azure environment, PowerShell version and host. |
| `connection_diagnostics.json` | Server, resource group and database names, and the result of the two connection tests. |

No access token is written. Before writing, the tool masks anything that looks like a token, an e-mail style account name or a GUID, and your profile path. The masking is pattern based: an error message from Azure or SQL Server could still contain a display name or a user name that is not in e-mail form. Read the logs before you share them. The on-screen log is not masked and shows the account you signed in with.

The Az modules may save your sign-in context on the computer, according to their own settings. Run `Disconnect-AzAccount` to remove it.

## Safety notes

- The tool runs only read queries against the database.
- Exported files can contain sensitive things that are part of the definitions, such as literal values in procedures or defaults.
- Do not commit exports or logs to a public repository.

## Known limitations

- Azure SQL Database only. Dedicated SQL pools are not supported.
- Not exported: `CREATE SCHEMA`, user-defined types, sequences, synonyms, partition functions and schemes, users, roles, permissions, extended properties, row-level security policies, full-text objects, statistics, database-level triggers, external data sources, file formats and credentials.
- Not reproduced: fill factor, data compression and other index options except `IGNORE_DUP_KEY`; ordered columnstore; `NOT FOR REPLICATION`; untrusted constraint state; temporal history retention; trigger firing order; XML schema collections; vector dimensions; sparse column sets; external table reject options.
- XML, spatial and hash indexes appear only as a comment.
- Memory-optimized, graph and ledger tables are not scripted correctly.
- Always Encrypted columns are scripted without encryption, with a warning comment.
- Collation is written only when a column differs from the database default.
- Combined scripts are sorted by name, not by dependency. A view that uses another view, or a table that uses a function, may need to be run again or reordered. Create schemas and types first.
- Exporting different databases into one folder mixes their files and overwrites names they share. Use one folder per database.
- Old files are never deleted, including an older combined file for a type you did not select this time.
- Module definitions are what SQL Server stores. After `sp_rename`, the text can still show the old name.
- The window can stop responding while a large query runs.

## Troubleshooting

- **"The specified module was not loaded"**: repeat the install command in the same kind of PowerShell you use to run the script.
- **Script is blocked**: run it with the `-ExecutionPolicy Bypass` command above, or unblock the ZIP before extracting.
- **Login failed for user**: your Entra identity is not a user in that database. See Permissions.
- **Client with IP address is not allowed**: add a firewall rule for your IP on the server in the Azure portal.
- **No subscriptions or servers**: check the tenant (`-TenantId`) and your Azure role.
- **"No definition returned"**: the object is encrypted or CLR, you lack `VIEW DEFINITION`, or it was dropped after the list loaded.
- **Anything else**: read `exception_dump.txt` in the diagnostics folder shown in Step 1.

## Tests

- `pwsh -NoProfile -File ./tests/Test-AzureSqlDdlExporter.ps1` runs offline tests with made-up catalog rows.
- `tests/Test-WithSqlServer.ps1` exports a database from a real SQL Server, rebuilds it from the scripts and compares the two. It creates and drops databases named `DdlTestSource` and `DdlTestCopy`, so only use a throwaway server.

Both run on GitHub after every push. Signing in to Azure and exporting from Azure SQL have not been tested.

## License

MIT. See `LICENSE`.
