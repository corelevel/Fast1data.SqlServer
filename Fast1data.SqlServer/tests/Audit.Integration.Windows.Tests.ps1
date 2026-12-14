# Snapshot the source files so new audit files and records do not change this run's fixture.
# Expected results are read directly from SQL Server using the snapshot.
# The SQL login must be allowed to create/drop a database and read audit files.
# The Windows user needs read/write access to Folder to create and remove a fixture subfolder.
# The SQL Server service must be able to read that subfolder (including inherited permissions).
# Use a UNC path for a remote server; a local path must refer to the same files on both hosts.
Describe 'Live audit import from Windows' -Tag 'Windows', 'Integration' -Skip:(-not $IsWindows) {
	BeforeAll {
		$script:testDatabaseCreated = $false
		$script:fixtureFolderCreated = $false
		$connectionString = $env:FAST1_TEST_AUDIT_SQL_CONN_STR
		$sourceFolder = $env:FAST1_TEST_AUDIT_FOLDER

		if ([string]::IsNullOrWhiteSpace($connectionString)) {
			throw 'Set FAST1_TEST_AUDIT_SQL_CONN_STR to select a disposable SQL test target.'
		}
		if ([string]::IsNullOrWhiteSpace($sourceFolder)) {
			throw 'Set FAST1_TEST_AUDIT_FOLDER to the folder containing audit files.'
		}

		# Windows discovery uses the current identity, independently of the SQL login.
		if (-not (Test-Path -LiteralPath $sourceFolder -PathType Container -ErrorAction Stop)) {
			throw "Audit folder is missing or inaccessible to the current Windows user: $sourceFolder"
		}
		$script:sourceFolder = [System.IO.Path]::TrimEndingDirectorySeparator(
			(Get-Item -LiteralPath $sourceFolder -ErrorAction Stop).FullName
		)
		# Enumerate once. Later arrivals stay outside this run's fixture.
		$filesToCopy = @(Get-ChildItem -LiteralPath $script:sourceFolder -Filter '*.sqlaudit' -File -ErrorAction Stop)
		if ($filesToCopy.Count -eq 0) {
			throw "No .sqlaudit files found in $script:sourceFolder."
		}
		$script:fixtureFolderName = "fast1_audit_fixture_$([guid]::NewGuid().ToString('N'))"
		$script:folder = [System.IO.Path]::GetFullPath((Join-Path $script:sourceFolder $script:fixtureFolderName))
		$null = New-Item -Path $script:folder -ItemType Directory -ErrorAction Stop
		$script:fixtureFolderCreated = $true
		foreach ($file in $filesToCopy) {
			Copy-Item -LiteralPath $file.FullName -Destination $script:folder -ErrorAction Stop
		}

		$script:moduleRoot = Split-Path -Parent $PSScriptRoot
		Import-Module (Join-Path $script:moduleRoot 'Fast1data.SqlServer.psd1') -Force
		. (Join-Path $PSScriptRoot 'fixtures/Import-SharedHelperDependency.ps1') -DistributionRoot $script:moduleRoot

		function Invoke-AuditTestSql {
			param (
				[Parameter(Mandatory)]
				[string]$Query,
				[string]$ConnStr = $script:testConnectionString,
				[hashtable]$Parameters = @{},
				[switch]$Scalar
			)
			$connection = [Microsoft.Data.SqlClient.SqlConnection]::new($ConnStr)
			$command = $null
			try {
				$connection.Open()
				$command = $connection.CreateCommand()
				$command.CommandText = $Query
				$command.CommandTimeout = 120
				foreach ($entry in $Parameters.GetEnumerator()) {
					$null = $command.Parameters.AddWithValue("@$($entry.Key)", $entry.Value)
				}
				if ($Scalar) {
					return $command.ExecuteScalar()
				}
				$null = $command.ExecuteNonQuery()
			}
			finally {
				if ($null -ne $command) {
					$command.Dispose()
				}
				$connection.Dispose()
			}
		}

		$builder = [Microsoft.Data.SqlClient.SqlConnectionStringBuilder]::new($connectionString)
		$builder['Initial Catalog'] = 'master'
		$builder['Pooling'] = $false
		$script:masterConnectionString = $builder.ConnectionString
		function Get-AuditTestSourceFile {
			Invoke-AuditTestSql -ConnStr $script:masterConnectionString -Scalar `
				-Parameters @{ file_pattern = "$($script:folder.TrimEnd('\'))\*.sqlaudit" } -Query @'
select (
	select file_name, count_big(*) as record_count
	from sys.fn_get_audit_file(@file_pattern, default, default)
	group by file_name
	for json path
);
'@ | ConvertFrom-Json
		}

		function Assert-AuditTestRowCount {
			param ([long]$Expected = $script:expectedRowCount)

			$actual = Invoke-AuditTestSql -Query 'select count_big(*) from dbo.fast1_audit;' -Scalar
			$reason = 'the imported row count must match the closed audit fixture'
			if ($actual -ne $Expected) {
				try {
					$currentSourceCount = [long](Get-AuditTestSourceFile | Measure-Object -Property record_count -Sum).Sum
					$reason = "the source fixture contained $script:expectedRowCount records at setup and now contains $currentSourceCount; dbo.fast1_audit contains $actual records"
					if ($currentSourceCount -ne $script:expectedRowCount) {
						$reason += '. The audit fixture changed during the test run. Supply closed, immutable .sqlaudit files; a running audit can record the test setup and import statements'
					}
				}
				catch {
					$reason += "; rereading the source fixture failed: $($_.Exception.Message)"
				}
			}
			$actual | Should -Be $Expected -Because $reason
		}

		# Establish expectations independently of Invoke-Fast1Audit and its procedures.
		$sourceFiles = @(Get-AuditTestSourceFile)
		$script:expectedRowCount = [long]0
		$script:expectedAuditGuids = @(
			foreach ($sourceFile in $sourceFiles) {
				$fileName = ($sourceFile.file_name -split '[\\/]')[-1]
				if ($fileName -notmatch '^.+_(?<AuditGuid>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})_\d+_\d+\.sqlaudit$') {
					throw "The fixture contains an unexpected audit filename: $fileName"
				}
				$script:expectedRowCount += [long]$sourceFile.record_count
				[guid]$Matches.AuditGuid
			}
		) | Sort-Object -Unique
		if ($script:expectedRowCount -le 0) {
			throw "No audit records found in $script:folder. Supply closed, nonempty .sqlaudit files."
		}
		Write-Information "Source fixture: $script:expectedRowCount records in $($sourceFiles.Count) file(s)." -InformationAction Continue

		$script:testDatabaseName = "fast1_audit_test_$([guid]::NewGuid().ToString('N'))"
		Invoke-AuditTestSql -ConnStr $script:masterConnectionString `
			-Query "create database [$script:testDatabaseName];"
		$script:testDatabaseCreated = $true
		$builder['Initial Catalog'] = $script:testDatabaseName
		$script:testConnectionString = $builder.ConnectionString
		$script:importArguments = @{
			ConnStr = $script:testConnectionString
			Folder = $script:folder
			ErrorAction = 'Stop'
		}
		foreach ($schemaFile in @('tables.sql', 'sprocs.sql')) {
			$sql = Get-Content -LiteralPath (Join-Path $script:moduleRoot "schema/audit/$schemaFile") -Raw
			foreach ($batch in [regex]::Split($sql, '(?im)^\s*go\s*(?:--.*)?$')) {
				if (-not [string]::IsNullOrWhiteSpace($batch)) {
					Invoke-AuditTestSql -Query $batch
				}
			}
		}
	}

	BeforeEach {
		# Only the uniquely named database created by this suite is reset.
		Invoke-AuditTestSql -Query @'
delete from dbo.fast1_audit;
delete from dbo.import_state;
delete from dbo.ignored_action_id_class_type;
'@
	}

	AfterAll {
		try {
			if ($script:testDatabaseCreated) {
				Invoke-AuditTestSql -ConnStr $script:masterConnectionString -Query @"
alter database [$script:testDatabaseName] set single_user with rollback immediate;
drop database [$script:testDatabaseName];
"@
			}
		}
		finally {
			if ($script:fixtureFolderCreated) {
				# Only the exact child directory created by this suite may be removed.
				$fixturePath = [System.IO.Path]::GetFullPath($script:folder)
				if ([System.IO.Directory]::GetParent($fixturePath).FullName -ne $script:sourceFolder -or
					[System.IO.Path]::GetFileName($fixturePath) -cne $script:fixtureFolderName) {
					throw "Refusing to remove unexpected audit fixture path: $fixturePath"
				}
				Remove-Item -LiteralPath $fixturePath -Recurse -Force -ErrorAction Stop
			}
		}
	}

	It 'keeps the import procedure original three parameters' {
		$parameters = Invoke-AuditTestSql -Query @'
select name from sys.parameters
where object_id = object_id(N'dbo.stp_import_audit_files')
order by parameter_id for json path;
'@ -Scalar | ConvertFrom-Json
		@($parameters.name) | Should -Be @('@file_pattern', '@initial_file_name', '@audit_file_offset')
	}

	It 'returns only the latest non-stale checkpoint for each requested audit' {
		$auditGuid = [guid]::NewGuid()
		$latestFile = "$script:folder\contract_$($auditGuid)_0_2.sqlaudit"
		$states = Invoke-AuditTestSql -Query @'
insert dbo.import_state(file_name, audit_file_offset, audit_guid, modified_at, is_stale)
values (@older_file, 11, @audit_guid, sysutcdatetime(), 0),
	(@latest_file, 22, @audit_guid, sysutcdatetime(), 0),
	(@stale_file, 33, @audit_guid, sysutcdatetime(), 1),
	(@other_file, 44, @other_guid, sysutcdatetime(), 0);
declare @audit_guids dbo.guid_array;
insert @audit_guids values (@audit_guid);
declare @states table(audit_guid uniqueidentifier, file_name nvarchar(260), audit_file_offset bigint);
insert @states exec dbo.stp_get_import_state @audit_guids;
select (select * from @states for json path);
'@ -Parameters @{
			audit_guid = $auditGuid
			older_file = "$script:folder\contract_$($auditGuid)_0_1.sqlaudit"
			latest_file = $latestFile
			stale_file = "$script:folder\contract_$($auditGuid)_0_3.sqlaudit"
			other_file = "$script:folder\unrelated.sqlaudit"
			other_guid = [guid]::NewGuid()
		} -Scalar | ConvertFrom-Json

		@($states) | Should -HaveCount 1
		$states.audit_guid | Should -Be $auditGuid.ToString()
		$states.file_name | Should -BeExactly $latestFile
		$states.audit_file_offset | Should -Be 22
	}

	It 'marks a file stale through the separate procedure without replacing checkpoints' {
		Invoke-Fast1Audit @script:importArguments
		$fileName = Invoke-AuditTestSql -Query 'select top (1) file_name from dbo.import_state order by file_name;' -Scalar
		$checkpointQuery = 'select * from dbo.import_state order by file_name for json path;'
		$before = Invoke-AuditTestSql -Query $checkpointQuery -Scalar | ConvertFrom-Json
		Invoke-AuditTestSql -Query 'exec dbo.stp_mark_audit_file_stale @file_name;' -Parameters @{ file_name = $fileName }
		$after = Invoke-AuditTestSql -Query $checkpointQuery -Scalar
		$states = $after | ConvertFrom-Json
		$states | Should -HaveCount $before.Count
		@($states.import_state_id) | Should -Be @($before.import_state_id)
		@($states.audit_file_offset) | Should -Be @($before.audit_file_offset)
		($states | Where-Object { $_.file_name -eq $fileName }).is_stale | Should -BeTrue
		@($states | Where-Object { $_.is_stale }) | Should -HaveCount 1
		# Repeating the operation leaves the original stale marker timestamp intact.
		Invoke-AuditTestSql -Query 'exec dbo.stp_mark_audit_file_stale @file_name;' -Parameters @{ file_name = $fileName }
		Invoke-AuditTestSql -Query $checkpointQuery -Scalar | Should -BeExactly $after
		Assert-AuditTestRowCount
	}

	It 'imports the expected records and audit GUIDs from real audit files using Windows discovery' {
		$messages = @(Invoke-Fast1Audit @script:importArguments -Verbose 4>&1)

		Assert-AuditTestRowCount
		$actualGuids = Invoke-AuditTestSql -Query @'
select distinct audit_guid from dbo.fast1_audit order by audit_guid for json path;
'@ -Scalar | ConvertFrom-Json
		@($actualGuids.audit_guid | Sort-Object) |
			Should -Be @($script:expectedAuditGuids | ForEach-Object { $_.ToString() } | Sort-Object -Unique)
		$checkpointGuids = Invoke-AuditTestSql -Query @'
select distinct audit_guid from dbo.import_state order by audit_guid for json path;
'@ -Scalar | ConvertFrom-Json
		@($checkpointGuids.audit_guid | Sort-Object) |
			Should -Be @($script:expectedAuditGuids | ForEach-Object { $_.ToString() } | Sort-Object -Unique)
		($messages.Message -join "`n") | Should -BeLike "*$script:expectedRowCount audit records imported*"
	}

	It 'resumes from saved checkpoints without duplicating records on a second import' {
		Invoke-Fast1Audit @script:importArguments
		Assert-AuditTestRowCount
		$checkpointQuery = @'
select file_name, audit_file_offset, audit_guid, modified_at
from dbo.import_state order by file_name for json path;
'@
		$before = Invoke-AuditTestSql -Query $checkpointQuery -Scalar
		$before | Should -Not -Be '[]'

		$messages = @(Invoke-Fast1Audit @script:importArguments -Verbose 4>&1)

		Assert-AuditTestRowCount
		Invoke-AuditTestSql -Query $checkpointQuery -Scalar | Should -BeExactly $before
		($messages.Message -join "`n") | Should -Match '\[Verbose\] 0 audit records imported'
		($messages.Message -join "`n") | Should -Match '\[Verbose\] 0 audit records processed'
	}

	It 'marks the missing saved file stale, retains every checkpoint and audit row, and resumes afterward' {
		Invoke-Fast1Audit @script:importArguments
		Assert-AuditTestRowCount
		$auditGuid = $script:expectedAuditGuids[0]
		$replayRowCount = Invoke-AuditTestSql -Query 'select count_big(*) from dbo.fast1_audit where audit_guid = @audit_guid;' `
			-Parameters @{ audit_guid = $auditGuid } -Scalar
		$lastOriginalId = Invoke-AuditTestSql -Query 'select max(fast1_audit_id) from dbo.fast1_audit;' -Scalar
		$otherCheckpointsQuery = 'select * from dbo.import_state where audit_guid <> @audit_guid order by file_name for json path;'
		$otherCheckpoints = Invoke-AuditTestSql -Query $otherCheckpointsQuery -Parameters @{ audit_guid = $auditGuid } -Scalar
		# Sort after every real filename so an unfiltered stale checkpoint would force repeated replay.
		$missingFile = "$script:folder\zzzz_missing_$($auditGuid)_0_0.sqlaudit"
		Invoke-AuditTestSql -Query @'
insert dbo.import_state(file_name, audit_file_offset, audit_guid, modified_at)
values (@file_name, 0, @audit_guid, sysutcdatetime());
'@ -Parameters @{ file_name = $missingFile; audit_guid = $auditGuid }
		$checkpointCount = Invoke-AuditTestSql -Query 'select count_big(*) from dbo.import_state;' -Scalar
		$lastCheckpointId = Invoke-AuditTestSql -Query 'select max(import_state_id) from dbo.import_state;' -Scalar

		$messages = @(Invoke-Fast1Audit @script:importArguments -WarningAction Continue -Verbose 3>&1 4>&1)

		$warnings = @($messages | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
		$warnings | Should -HaveCount 1
		$warnings[0].Message | Should -Match ([regex]::Escape($missingFile))
		$warnings[0].Message | Should -Match ([regex]::Escape($auditGuid.ToString()))
		$warnings[0].Message | Should -Match '(?i)missing.*replay'
		$warnings[0].Message | Should -Match '(?i)duplicat'
		$warnings[0].Message | Should -Match '(?i)stale'
		Invoke-AuditTestSql -Query 'select count_big(*) from dbo.import_state where import_state_id <= @last_id;' `
			-Parameters @{ last_id = $lastCheckpointId } -Scalar | Should -Be $checkpointCount
		Invoke-AuditTestSql -Query 'select is_stale from dbo.import_state where file_name = @file_name;' `
			-Parameters @{ file_name = $missingFile } -Scalar | Should -BeTrue
		Assert-AuditTestRowCount -Expected ($script:expectedRowCount + $replayRowCount)
		# Identity values distinguish retained history from replacement rows.
		Invoke-AuditTestSql -Query 'select count_big(*) from dbo.fast1_audit where fast1_audit_id <= @last_id;' `
			-Parameters @{ last_id = $lastOriginalId } -Scalar | Should -Be $script:expectedRowCount
		Invoke-AuditTestSql -Query $otherCheckpointsQuery -Parameters @{ audit_guid = $auditGuid } -Scalar |
			Should -BeExactly $otherCheckpoints

		$repeatMessages = @(Invoke-Fast1Audit @script:importArguments -Verbose 3>&1 4>&1)
		@($repeatMessages | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }) | Should -HaveCount 0
		Assert-AuditTestRowCount -Expected ($script:expectedRowCount + $replayRowCount)
		($repeatMessages.Message -join "`n") | Should -Match '\[Verbose\] 0 audit records processed'
	}

	It 'retains checkpoints when the current table script is rerun' {
		Invoke-Fast1Audit @script:importArguments
		$checkpointQuery = 'select import_state_id, file_name, audit_file_offset, audit_guid, modified_at from dbo.import_state order by file_name for json path;'
		$before = Invoke-AuditTestSql -Query $checkpointQuery -Scalar
		$sql = Get-Content -LiteralPath (Join-Path $script:moduleRoot 'schema/audit/tables.sql') -Raw
		foreach ($iteration in 1..2) {
			foreach ($batch in [regex]::Split($sql, '(?im)^\s*go\s*(?:--.*)?$')) {
				if (-not [string]::IsNullOrWhiteSpace($batch)) {
					Invoke-AuditTestSql -Query $batch
				}
			}
			Invoke-AuditTestSql -Query $checkpointQuery -Scalar | Should -BeExactly $before
			Invoke-AuditTestSql -Query 'select count_big(*) from dbo.import_state where is_stale <> 0 or is_stale is null;' -Scalar |
				Should -Be 0
		}
		Assert-AuditTestRowCount
	}

	It 'keeps an invalid offset in an existing file as an error without replay' {
		Invoke-Fast1Audit @script:importArguments
		Invoke-AuditTestSql -Query 'update dbo.import_state set audit_file_offset = 9223372036854775807;'
		$checkpointQuery = 'select * from dbo.import_state order by file_name for json path;'
		$before = Invoke-AuditTestSql -Query $checkpointQuery -Scalar
		$caught = $null
		$warnings = @(
			try {
				Invoke-Fast1Audit @script:importArguments -WarningAction Continue 3>&1
			}
			catch {
				$caught = $_
			}
		)

		$caught | Should -Not -BeNullOrEmpty
		$caught.Exception.InnerException | Should -BeOfType ([Microsoft.Data.SqlClient.SqlException])
		$warnings | Should -HaveCount 0
		Assert-AuditTestRowCount
		Invoke-AuditTestSql -Query $checkpointQuery -Scalar | Should -BeExactly $before
	}

	It 'keeps an unreadable saved file as an error without replay' {
		Invoke-Fast1Audit @script:importArguments
		$checkpointQuery = 'select * from dbo.import_state order by file_name for json path;'
		$before = Invoke-AuditTestSql -Query $checkpointQuery -Scalar
		$fileName = Invoke-AuditTestSql -Query 'select top (1) file_name from dbo.import_state order by file_name desc;' -Scalar
		$fileLock = [System.IO.File]::Open($fileName, 'Open', 'Read', 'None')
		$caught = $null
		try {
			$warnings = @(
				try {
					Invoke-Fast1Audit @script:importArguments -WarningAction Continue 3>&1
				}
				catch {
					$caught = $_
				}
			)

			$caught | Should -Not -BeNullOrEmpty
			$caught.Exception.InnerException | Should -BeOfType ([Microsoft.Data.SqlClient.SqlException])
			$warnings | Should -HaveCount 0
			Assert-AuditTestRowCount
			Invoke-AuditTestSql -Query $checkpointQuery -Scalar | Should -BeExactly $before
		}
		finally {
			$fileLock.Dispose()
		}
	}

	It 'keeps the stale marker and preserves history when a later import fails' {
		Invoke-Fast1Audit @script:importArguments
		$auditGuid = $script:expectedAuditGuids[0]
		Invoke-AuditTestSql -Query @'
insert dbo.import_state(file_name, audit_file_offset, audit_guid, modified_at)
values (@file_name, 0, @audit_guid, sysutcdatetime());
alter table dbo.fast1_audit with nocheck add constraint ck_replay_failure check (1 = 0);
'@ -Parameters @{ file_name = "$script:folder\zzzz_missing_$($auditGuid)_0_0.sqlaudit"; audit_guid = $auditGuid }
		$checkpointQuery = 'select * from dbo.import_state order by file_name for json path;'
		$before = Invoke-AuditTestSql -Query $checkpointQuery -Scalar
		$caught = $null
		try {
			$warnings = @(
				try {
					Invoke-Fast1Audit @script:importArguments -WarningAction Continue 3>&1
				}
				catch {
					$caught = $_
				}
			)

			$caught | Should -Not -BeNullOrEmpty
			$caught.Exception.InnerException | Should -BeOfType ([Microsoft.Data.SqlClient.SqlException])
			$caught.Exception.Message | Should -Match 'ck_replay_failure'
			$warnings | Should -HaveCount 1
			Assert-AuditTestRowCount
			$after = Invoke-AuditTestSql -Query $checkpointQuery -Scalar | ConvertFrom-Json
			$missing = @($after | Where-Object { $_.file_name -like '*zzzz_missing_*' })
			$missing | Should -HaveCount 1
			$missing[0].is_stale | Should -BeTrue
			$unchanged = @($after | Where-Object { $_.file_name -notlike '*zzzz_missing_*' }) | ConvertTo-Json -Depth 5 -Compress
			$expected = @(($before | ConvertFrom-Json) | Where-Object { $_.file_name -notlike '*zzzz_missing_*' }) | ConvertTo-Json -Depth 5 -Compress
			$unchanged | Should -BeExactly $expected
		}
		finally {
			Invoke-AuditTestSql -Query 'alter table dbo.fast1_audit drop constraint ck_replay_failure;'
		}
	}

	It 'advances checkpoints for ignored records and does not reread them on the next import' {
		Invoke-Fast1Audit @script:importArguments
		Assert-AuditTestRowCount
		# Ignore every action/class in this fixture, then import it afresh.
		Invoke-AuditTestSql -Query @'
insert dbo.ignored_action_id_class_type(server_instance_name, action_id, class_type)
select distinct server_instance_name, action_id, class_type from dbo.fast1_audit;
delete from dbo.fast1_audit;
delete from dbo.import_state;
'@
		$messages = @(Invoke-Fast1Audit @script:importArguments -Verbose 4>&1)

		Assert-AuditTestRowCount -Expected 0
		Invoke-AuditTestSql -Query 'select count_big(*) from dbo.import_state;' -Scalar | Should -BeGreaterThan 0
		($messages.Message -join "`n") | Should -BeLike "*$script:expectedRowCount audit records processed*"
		($messages.Message -join "`n") | Should -Match '\[Verbose\] 0 audit records imported'

		$repeatMessages = @(Invoke-Fast1Audit @script:importArguments -Verbose 4>&1)
		Assert-AuditTestRowCount -Expected 0
		($repeatMessages.Message -join "`n") | Should -Match '\[Verbose\] 0 audit records processed'
		($repeatMessages.Message -join "`n") | Should -Match '\[Verbose\] 0 audit records imported'
	}

	It 'resumes durable offsets after a lost response and closes the failed invocation connection' {
		InModuleScope Fast1data.SqlServer -Parameters @{ Arguments = $script:importArguments } {
			$script:originalAuditImport = Get-Command Import-SqlAuditFile
			$script:interruptAuditOnce = $true
			$script:interruptedConnection = $null
			Mock Import-SqlAuditFile {
				param ($SqlConn, $Folder, $AuditGuid, $FileName, $FileOffset)
				$script:interruptedConnection = $SqlConn
				$result = & $script:originalAuditImport -SqlConn $SqlConn -Folder $Folder -AuditGuid $AuditGuid -FileName $FileName -FileOffset $FileOffset
				if ($script:interruptAuditOnce) {
					$script:interruptAuditOnce = $false
					throw 'Controlled lost response after durable audit import'
				}
				$result
			}
			{ Invoke-Fast1Audit @Arguments } | Should -Throw '*Controlled lost response*'
			$script:interruptedConnection.State | Should -Be 'Closed'
		}
		Invoke-AuditTestSql -Query 'select count_big(*) from dbo.import_state;' -Scalar | Should -BeGreaterThan 0
		Invoke-Fast1Audit @script:importArguments
		Assert-AuditTestRowCount
	}
}
