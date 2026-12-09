@{
    SchemaVersion = 1
    Name = 'Interactive desktop smoke'
    Steps = @(
        @{
            Id = 'admin-desktop'
            Account = 'Administrator'
            Integrity = 'Limited'
            Action = 'Script'
            Script = 'smoke.ps1'
        }
        @{
            Id = 'standard-desktop'
            Account = 'Standard'
            Integrity = 'Limited'
            Action = 'Script'
            Script = 'smoke.ps1'
        }
    )
}
