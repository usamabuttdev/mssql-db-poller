# Client Guide: SQL Server Changes and the Schema Git Poller

This document has two parts.

**Part 1 — How you change the database**

- Connect to the database
- Change (alter) columns
- Add new columns
- Add new tables

You can work in two ways:

1. **sqlcmd** (command line)
2. **MSSQL Client** on your computer (for example: Azure Data Studio, SQL Server Management Studio / SSMS)

**Part 2 — How the MSSQL Schema Git Poller works**

- What the poller does after you change tables or columns
- How it saves structure to `schema.json` and Git
- How it notifies Paperclip when a schema change is detected

---

# Part 1 — How to change tables in SQL Server

## Important notes before you start

- Always make a **backup** or work on a **test** database first when you can.
- Changing a table can affect the application that uses that table.
- If you are not sure, ask your developer or DBA before you run `ALTER` or `CREATE` commands.
- You need a user name and password with permission to change tables.

---

## Part 1: Connect to the database

### Option A — Using sqlcmd

Open a terminal (Command Prompt, PowerShell, or Linux terminal) and run:

```bash
sqlcmd -S dev.cqv82ucmgull.us-east-1.rds.amazonaws.com,1433 -U IO_JUYI_Avy_zi8w -d STOREFRONT -N -C
```

What each part means:


| Part            | Meaning                      |
| --------------- | ---------------------------- |
| `-S ...`        | Server address and port      |
| `-U ...`        | Your user name               |
| `-d STOREFRONT` | Database name                |
| `-N`            | Encrypt the connection       |
| `-C`            | Trust the server certificate |


sqlcmd will ask for your **password**. Type it and press Enter.

To run one query and exit (example: look at products):

```bash
sqlcmd -S dev.cqv82ucmgull.us-east-1.rds.amazonaws.com,1433 -U IO_JUYI_Avy_zi8w -d STOREFRONT -N -C -Q "SELECT TOP (100) * FROM PRODUCT;"
```

Useful sqlcmd tips:

- After you connect, type your SQL, then type `GO` on a new line, then press Enter.
- Type `EXIT` to leave sqlcmd.

Example:

```sql
SELECT TOP (10) * FROM PRODUCT;
GO
```

---

### Option B — Using MSSQL Client on your computer

You can use **SQL Server Management Studio (SSMS)** or **Azure Data Studio**.

1. Open the client.
2. Choose **Connect** / **New Connection**.
3. Enter:


| Field          | Value                                               |
| -------------- | --------------------------------------------------- |
| Server         | `dev.cqv82ucmgull.us-east-1.rds.amazonaws.com,1433` |
| Authentication | SQL Server Authentication                           |
| Login          | `IO_JUYI_Avy_zi8w`                                  |
| Password       | (your password)                                     |
| Database       | `STOREFRONT`                                        |


1. If asked about encryption / certificate, choose the option that allows trust / encrypt (same idea as `-N -C` in sqlcmd).
2. Click **Connect**.
3. Open a **New Query** window.
4. Make sure the database at the top is **STOREFRONT**.
5. Write your SQL and click **Execute** (or press F5).

To check data first:

```sql
SELECT TOP (100) * FROM PRODUCT;
```

---

## Part 2: Look at a table before you change it

It is good to see the table first.

**See sample rows:**

```sql
SELECT TOP (100) * FROM PRODUCT;
```

**See column names and types** (sqlcmd or MSSQL Client):

```sql
SELECT
    COLUMN_NAME,
    DATA_TYPE,
    CHARACTER_MAXIMUM_LENGTH,
    IS_NULLABLE
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_NAME = 'PRODUCT'
ORDER BY ORDINAL_POSITION;
```

Replace `PRODUCT` with your table name.

---

## Part 3: Add a new column

Use `ALTER TABLE ... ADD`.

**Example:** Add a text column called `Notes` to table `PRODUCT`:

```sql
ALTER TABLE PRODUCT
ADD Notes NVARCHAR(255) NULL;
```

**Example:** Add a number column:

```sql
ALTER TABLE PRODUCT
ADD ExtraQty INT NULL;
```

**Example:** Add a date column:

```sql
ALTER TABLE PRODUCT
ADD LastCheckedAt DATETIME2 NULL;
```

Notes:

- `NULL` means the column can be empty for old rows.
- If you use `NOT NULL`, you must also give a default value for existing rows, or the command may fail.

**Example with default (for NOT NULL):**

```sql
ALTER TABLE PRODUCT
ADD IsActive BIT NOT NULL
CONSTRAINT DF_PRODUCT_IsActive DEFAULT (1);
```

---

## Part 4: Change (alter) an existing column

### Change the data type or size

**Example:** Make a text column longer:

```sql
ALTER TABLE PRODUCT
ALTER COLUMN Notes NVARCHAR(500) NULL;
```

**Example:** Change type (be careful — data must fit the new type):

```sql
ALTER TABLE PRODUCT
ALTER COLUMN ExtraQty BIGINT NULL;
```

### Rename a column

In modern SQL Server:

```sql
EXEC sp_rename 'PRODUCT.Notes', 'ProductNotes', 'COLUMN';
```

This renames `Notes` to `ProductNotes` on table `PRODUCT`.

### Allow or stop empty values

Allow empty values:

```sql
ALTER TABLE PRODUCT
ALTER COLUMN Notes NVARCHAR(255) NULL;
```

Stop empty values (only if every row already has a value):

```sql
ALTER TABLE PRODUCT
ALTER COLUMN Notes NVARCHAR(255) NOT NULL;
```

---

## Part 5: Remove a column

**Warning:** This deletes the column and its data.

```sql
ALTER TABLE PRODUCT
DROP COLUMN Notes;
```

Only do this if you are sure the application does not need that column.

---

## Part 6: Add a new table

Use `CREATE TABLE`.

**Simple example:**

```sql
CREATE TABLE ProductTag (
    TagId INT NOT NULL PRIMARY KEY,
    ProductId INT NOT NULL,
    TagName NVARCHAR(100) NOT NULL,
    CreatedAt DATETIME2 NOT NULL DEFAULT (SYSUTCDATETIME())
);
```

**Another example with auto number (identity):**

```sql
CREATE TABLE AuditLog (
    LogId INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TableName NVARCHAR(128) NOT NULL,
    ActionName NVARCHAR(50) NOT NULL,
    CreatedAt DATETIME2 NOT NULL DEFAULT (SYSUTCDATETIME())
);
```

After you create it, check:

```sql
SELECT TOP (10) * FROM ProductTag;
```

---

## Part 7: Add many columns at once

```sql
ALTER TABLE PRODUCT
ADD
    ColorCode NVARCHAR(20) NULL,
    WeightGrams DECIMAL(10,2) NULL,
    IsFeatured BIT NOT NULL CONSTRAINT DF_PRODUCT_IsFeatured DEFAULT (0);
```

---

## Part 8: Common mistakes (and how to avoid them)


| Problem                                    | What to do                                                                  |
| ------------------------------------------ | --------------------------------------------------------------------------- |
| "Invalid object name"                      | Check the table name. Use the correct database (`STOREFRONT`).              |
| "Cannot insert the value NULL"             | Existing rows have empty values. Use `NULL` first, or set a default.        |
| "String or binary data would be truncated" | New size is too small for current data. Make the column larger.             |
| Permission error                           | Your login needs rights to alter tables. Ask the admin.                     |
| App breaks after change                    | The application may expect the old column name or type. Tell the developer. |


---

## Part 9: Safe work order (recommended)

1. Connect to the database.
2. Look at the table (`SELECT` and column list).
3. Write the `ALTER` / `CREATE` command.
4. Run it on a test database first if possible.
5. Run it on the real database.
6. Check again with `SELECT`.
7. Tell the development team what you changed.

---

## Quick copy-paste examples

### Connect with sqlcmd

```bash
sqlcmd -S dev.cqv82ucmgull.us-east-1.rds.amazonaws.com,1433 -U IO_JUYI_Avy_zi8w -d STOREFRONT -N -C
```

### Add a column

```sql
ALTER TABLE PRODUCT
ADD Notes NVARCHAR(255) NULL;
GO
```

### Change a column size

```sql
ALTER TABLE PRODUCT
ALTER COLUMN Notes NVARCHAR(500) NULL;
GO
```

### Create a table

```sql
CREATE TABLE MyNewTable (
    Id INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    Name NVARCHAR(100) NOT NULL,
    CreatedAt DATETIME2 NOT NULL DEFAULT (SYSUTCDATETIME())
);
GO
```

---

## Need help?

If a command fails, copy the **full error message** and send it to your technical contact. Also say:

- Which table you changed
- The exact SQL you ran
- Whether you used sqlcmd or MSSQL Client

That makes it much easier to fix the problem.

---

---

# Part 2 — MSSQL Schema Git Poller

(How the system notices your database changes)

---

## What is the Schema Git Poller?

The **MSSQL Schema Git Poller** is a small program that runs on a server.

Its job is simple:

1. Look at the database structure (tables and columns).
2. Save that structure in a file called `schema.json`.
3. If something changed, save the change in **Git** (version history).
4. Tell **Paperclip** that a schema change happened (heartbeat).

You do **not** need to run this program yourself when you change a table.
You only change the database (with sqlcmd or MSSQL Client, as shown above).
The poller will notice the change on its next check.

---

## Why do we use it?

When someone adds a table, adds a column, or changes a column, the application team needs to know.

Without the poller:

- Changes can be forgotten.
- Nobody has a clear history of “what the database looked like before.”

With the poller:

- Every structure change is recorded in Git.
- Paperclip gets a signal so follow-up work can start.
- The team can compare old and new structure easily.

**Important:** The poller watches **structure** (tables and columns), not the data inside rows.
If you only update product prices or names, the poller does **not** treat that as a schema change.

---

## What does the poller watch?

It reads the official SQL Server list of columns:

- Schema name (for example `dbo`)
- Table name
- Column name
- Column position
- Data type (for example `nvarchar`, `int`)
- Length / precision / scale
- Can the column be empty? (`NULL` or `NOT NULL`)

It does **not** need to read your product rows or customer data for this job.

---

## How it works, step by step

Think of it as a loop that repeats on a timer (by default every **5 minutes** / 300 seconds).

### Step 1 — Connect and ask SQL Server

The poller connects to the same kind of server you use, for example:

- Server: your MSSQL host (port 1433)
- Database: `STOREFRONT`
- Login: a configured SQL user

It runs a query on `INFORMATION_SCHEMA.COLUMNS` (the system list of all columns).

### Step 2 — Write `schema.json`

The result is saved as a clean JSON file:

```text
schema.json
```

This file is a snapshot of the database structure.
It is written in a stable order, so small noise (like time of day) does not create a fake “change.”

### Step 3 — Compare with Git

Git already has the previous version of `schema.json`.

- If the new file is **the same** as before → nothing else happens.
Log message idea: *No schema changes detected*
- If the new file is **different** → Git creates a new commit.
Commit message idea: `schema: update STOREFRONT structure`

So each real structure change becomes one Git commit.

### Step 4 — Send a Paperclip heartbeat

Only when a commit was created, the poller calls Paperclip:

- Reason: `schema_change`
- Database name: for example `STOREFRONT`

If the first call fails, it tries **one more time**.
Even if the heartbeat fails, the Git commit is kept. The history is not lost.

### Step 5 — Wait, then repeat

Unless it is running in “one shot” mode (for cron), the poller sleeps for the poll interval, then starts again at Step 1.

---

## Picture of the flow

```text
  You change the database
  (ADD column, ALTER column, CREATE table, ...)
              |
              v
  Poller wakes up (every few minutes)
              |
              v
  Read current tables/columns from MSSQL
              |
              v
  Write schema.json
              |
              +-- same as last time? --> stop (no commit, no heartbeat)
              |
              +-- different?
                        |
                        v
                 Git commit
                        |
                        v
                 Paperclip heartbeat
                        |
                        v
                 Sleep, then check again later
```

---

## What happens after YOU change the database?

Example: you run this in MSSQL Client or sqlcmd:

```sql
ALTER TABLE PRODUCT
ADD Notes NVARCHAR(255) NULL;
```

What you should expect:

1. Your change is live in SQL Server right away.
2. The poller may not notice it for up to one poll interval (for example up to 5 minutes).
3. On the next successful poll, `schema.json` will include the new `Notes` column.
4. Git will get a new commit for that change.
5. Paperclip will receive a `schema_change` heartbeat for database `STOREFRONT`.

You do **not** need to edit `schema.json` by hand.
You do **not** need to make the Git commit yourself for schema detection.
Just change the database; the poller does the rest.

---

## What counts as a “schema change”?

These **will** be detected (after the next poll):


| You did this               | Detected?                             |
| -------------------------- | ------------------------------------- |
| Create a new table         | Yes                                   |
| Add a new column           | Yes                                   |
| Change column type or size | Yes                                   |
| Change NULL / NOT NULL     | Yes                                   |
| Drop (remove) a column     | Yes                                   |
| Drop (remove) a table      | Yes                                   |
| Rename a column            | Yes (old name gone, new name appears) |


These **will not** be treated as schema changes:


| You did this                          | Detected as schema change? |
| ------------------------------------- | -------------------------- |
| Insert / update / delete row data     | No                         |
| Change only indexes (in many cases)   | Usually no*                |
| Change only views / stored procedures | Usually no*                |


 The current poller is based on **columns**. It focuses on table/column structure from `INFORMATION_SCHEMA.COLUMNS`.

---

## Two ways the poller can run

### A) Continuous loop (default)

```bash
./poll-schema.sh
```

- Keeps running
- Checks again after `POLL_INTERVAL_SECONDS` (default 300 = 5 minutes)

### B) One-shot (often used with cron)

```bash
ONESHOT=1 ./poll-schema.sh
```

- Runs one check
- Exits
- Cron can start it every 5 minutes, for example

Clients normally do not start these commands.
Your technical team installs and runs the poller on the server.

---

## What is inside `schema.json`? (simple view)

The file looks like this idea:

```json
{
  "database": "STOREFRONT",
  "tables": {
    "dbo.PRODUCT": {
      "columns": [
        {
          "name": "ProductId",
          "type": "int",
          "maxLength": null,
          "precision": 10,
          "scale": 0,
          "nullable": false
        },
        {
          "name": "Notes",
          "type": "nvarchar",
          "maxLength": 255,
          "precision": null,
          "scale": null,
          "nullable": true
        }
      ]
    }
  }
}
```

You usually only look at this file if a developer asks you to, or if you want to confirm the poller saw your change.

---

## How to confirm your change was picked up

1. Make your SQL change (for example add a column).
2. Wait for one poll interval (or ask the team to run one poll now).
3. Ask the team to check:
  - Does `schema.json` show the new column/table?
  - Is there a new Git commit with message like `schema: update STOREFRONT structure`?
  - Did Paperclip receive a heartbeat with reason `schema_change`?

If the database change is visible in SQL, but Git did not change, tell support:

- Exact SQL you ran
- Time you ran it
- Table and column names

---

## Safety notes for clients

- The poller needs database login details and a Paperclip token. Those secrets stay in a private `.env` file. They are **not** committed to Git.
- The poller should use a SQL login that can **read** schema information. It does not need to change your tables for its normal job.
- Do not delete or rewrite `schema.json` by hand unless a developer asks you to.
- If two people change the schema at nearly the same time, the next poll still saves the **final** structure it sees. Git history shows when the snapshot changed.

---

## Short summary


| Question                    | Answer                                                                                 |
| --------------------------- | -------------------------------------------------------------------------------------- |
| What do I do as the client? | Change tables/columns with sqlcmd or MSSQL Client (Part 1 of this guide).              |
| What does the poller do?    | Reads structure, updates `schema.json`, commits to Git if changed, notifies Paperclip. |
| How fast?                   | On the next poll (often within a few minutes).                                         |
| Do I commit to Git myself?  | No, not for schema detection.                                                          |
| Does it watch row data?     | No — only table/column structure.                                                      |


---

## End-to-end example

1. You connect with sqlcmd or MSSQL Client to `STOREFRONT`.
2. You run:

```sql
CREATE TABLE ProductTag (
    TagId INT NOT NULL PRIMARY KEY,
    ProductId INT NOT NULL,
    TagName NVARCHAR(100) NOT NULL
);
```

1. You confirm:

```sql
SELECT TOP (10) * FROM ProductTag;
```

1. You wait for the poller (or the team runs one poll).
2. The poller writes the new table into `schema.json`.
3. Git gets a commit: `schema: update STOREFRONT structure`.
4. Paperclip gets a heartbeat: reason `schema_change`, database `STOREFRONT`.
5. The team can continue from there (review, docs, app updates, and so on).

That is the full path: **your SQL change → poller detects it → Git history + Paperclip signal**.