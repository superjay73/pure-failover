<#
.SYNOPSIS
This script takes care of Pure Recovery.
.DESCRIPTION
Use Pure SDK2 to recover a DR customer.
.PARAMETER help
Displays a help message.
.PARAMETER history
Displays a release history for this script.
.PARAMETER log
Specifies that you want the output messages to be written in a log file as well as on the screen.
.PARAMETER debugme
Turns off SilentlyContinue on unexpected error messages.
.PARAMETER inputfile
The name of a required input file that provides the desired config for
the target site.
.EXAMPLE
PureRecovery.ps1 -inputfile customer.json
-------------------------- Description --------------------------

The above example will recover the customer based on the input file 
"customer.json".
.LINK
https://epicor-corp.visualstudio.com/IT-Infrastructure/_git/
.NOTES
Author: Calhoun Clark (caclark@epicor.com)
#>

#-----------------------------------------------------------------------------#
# Parameters and Initial Setup                                                #
#-----------------------------------------------------------------------------#


# Parse Command Line
# The "Param" block must be the first line of the script, period.
Param
(
[parameter(mandatory = $false)] [switch]$help,
[parameter(mandatory = $false)] [switch]$history,
[parameter(mandatory = $false)] [switch]$log,
[parameter(mandatory = $false)] [switch]$debugme,

[parameter(mandatory = $true)] [string]$inputfile
)

# Stay Silent on errors unless $debugme
if (!$debugme) {$ErrorActionPreference = "SilentlyContinue"}
else {$ErrorActionPreference = "Continue"}



#-----------------------------------------------------------------------------#
# Main Functions                                                              #
#-----------------------------------------------------------------------------#

Function OutputLogData
{
    #############################################
    # This function is used to output log data  #
    # input: log category, log message          #
    # output: text to standard output           #
    #############################################
<#
.SYNOPSIS
Outputs messages to the screen and/or log file.
.DESCRIPTION
This function is used to produce screen and log output which is categorized, time stamped and color coded.
.NOTES
Author: Stephane Bourdeaud (sbourdeaud@nutanix.com)
.PARAMETER myCategory
This the category of message being outputed. If you want color coding, use either "INFO", "WARN", "ERROR" or "SUM".
.PARAMETER myMessage
This is the actual message you want to display.
.EXAMPLE
PS> OutputLogData -mycategory "ERROR" -mymessage "You must specify a cluster name!"
#>

    param
    (
        [string] $category,
        [string] $message
    )
    begin
    {
        $myvarDate = get-date
        $myvarFgColor = "Gray"
        switch ($category)
        {
            "INFO" {$myvarFgColor = "Green"}
            "WARN" {$myvarFgColor = "Yellow"}
            "ERROR" {$myvarFgColor = "Red"}
            "SUM" {$myvarFgColor = "Magenta"}
        }
    }
    process
    {
        Write-Host -ForegroundColor $myvarFgColor "$myvarDate [$category] $message"
        if ($log) {Write-Output "$myvarDate [$category] $message" >>$myvarOutputLogFile}
    }
    end
    {
        Remove-variable category
        Remove-variable message
        Remove-variable myvarDate
        Remove-variable myvarFgColor
    }
}

Function DisplayCustomerConfig ($CustomerConfig)
{
    OutputLogData -category "INFO" -message "------------ Customer Config for $($CustomerConfig.Customer) -------------------"
    OutputLogData -category "INFO" -message "Target Flash Array: $($CustomerConfig.TargetFlashArray)"
    $CustomerConfig.ProtectionGroups|ForEach-Object {
        OutputLogData -category "INFO" -message "  Protection Group: $($_.Name)"
        $_.Members|ForEach-Object {
            OutputLogData -category "INFO" -message "    Member: $($_.Name)"

            $_.ConnectToHosts|ForEach-Object {
                OutputLogData -category "INFO" -message "      Connect to Host: $($_)"
            }
            $_.ConnectToHostGroups|ForEach-Object {
                OutputLogData -category "INFO" -message "      Connect to HostGroup: $($_)"
            }
        }
    }
    OutputLogData -category "INFO" -message "--------------------------------------------------------------"
}



#-----------------------------------------------------------------------------#
# Main Program                                                                #
#-----------------------------------------------------------------------------#

$CustomerConfig = ConvertFrom-Json -InputObject (Get-Content $inputfile -Raw)
DisplayCustomerConfig($CustomerConfig)


# Get a credential with required access
$PureAdminCredential = Get-Credential -Message "Enter Admin Credential for Pure Flash Arrays"


$PureFlashArrayObject = Connect-Pfa2Array -EndPoint $CustomerConfig.TargetFlashArray -Credential $PureAdminCredential -IgnoreCertificateError
if (!$PureFlashArrayObject)
{   # error handling
    $ConnectError = $Error[0].Exception.Message
    OutputLogData -category "ERROR" -message "$ConnectError"
    exit
}
else #...otherwise show confirmation
{
    OutputLogData -category "INFO" -message "Connected to $($CustomerConfig.TargetFlashArray)."
}

ForEach ($Pg in $CustomerConfig.ProtectionGroups) {
    OutputLogData -category "INFO" -message "Checking Protection Group $($Pg.Name)"
    $PgSourceArrayShortName = $Pg.Name.split(':')[0]
    $PgSourceArrayShortNamePascalCase = (Get-Culture).TextInfo.ToTitleCase(($PgSourceArrayShortName -Replace '[^0-9A-Z]', ' ')) -Replace ' '
    $PgVolumeList = Invoke-Pfa2CliCommand -EndPoint $CustomerConfig.TargetFlashArray -Credential $PureAdminCredential -CommandText "purepgroup listobj $($Pg.Name) --type vol"
    
    #Disconnect-Pfa2Array -Array $PureFlashArrayObject
    #exit
    
    OutputLogData -Category "INFO" -message "Found Protected Volumes:"
    ForEach ($PgVolume in $PgVolumeList) {
        OutputLogData -Category "INFO" -message "  Volume: $PgVolume"
    }
    $PgSnapshots = Get-Pfa2ProtectionGroupSnapshot -Array $PureFlashArrayObject -Name $Pg.Name
    $PgLatestSnapshot = $PgSnapshots[-1]
    OutputLogData -category "INFO" -message "Found Latest Protection Group Snapshot:"
    OutputLogData -category "INFO" -message "  Snapshot Name:    $($PgLatestSnapshot.Name)"
    OutputLogData -category "INFO" -message "  Snapshot Created: $($PgLatestSnapshot.Created)"
    $myAnswer = Read-Host "Recover latest snapshot at Target Flash Array ? (Enter Y to continue or N to skip to next PG) "
    if ($myAnswer -notin ("Y", "y")) {
        OutputLogData -category "INFO" -message "Skipping this Protection Group due to User response."
        $J3 = $J3 + $_
        # Drain to bottom and iterate to next VM in input file.
    }
    else {
        "Command samples that could be run:"
        'New-Pfa2ProtectionGroup -Array $($PureFlashArrayObject) -Name ' + $($CustomerConfig.Customer) + ':' + $($Pg.Name).split(':')[0] + ' -SourceNames ' + $($PgLatestSnapshot.Name)
        'New-Pfa2ProtectionGroup -Array $($PureFlashArrayObject) -Name ' + $($CustomerConfig.Customer) + 'To' + $PgSourceArrayShortNamePascalCase + ' -SourceNames ' + $($PgLatestSnapshot.Name)
        #New-Pfa2ProtectionGroup -Array $PureFlashArrayObject -Name $CustomerConfig.Customer + ':' + $Pg.Name.split(':')[0] -SourceNames $PgLatestSnapshot.Name
        #New-Pfa2ProtectionGroup -Array $PureFlashArrayObject -Name $CustomerConfig.Customer + 'To' + $PgSourceArrayShortNamePascalCase -SourceNames $PgLatestSnapshot.Name
        #$CustomerConfig.Customer + ':' + $Pg.Name.split(':')[0]
    }
}


Disconnect-Pfa2Array -Array $PureFlashArrayObject
if ($?) {OutputLogData -category "INFO" -message "Disconnected from $($CustomerConfig.TargetFlashArray)."}