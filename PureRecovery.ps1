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

# Stay Silent on non-terminating errors unless $debugme
# Can be overridden with "-ErrorAction" param to cmdlets.
#if (!$debugme) {$ErrorActionPreference = "SilentlyContinue"}
#else {$ErrorActionPreference = "Continue"}
if (!$debugme) {$ErrorActionPreference = "Continue"}
else {$ErrorActionPreference = "Stop"}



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



Function Out-CustomerConfig
{
    param (
        [Parameter(Mandatory)]
        [PSCustomObject]$Config
    )
    OutputLogData -category "INFO" -message "------------ Customer Config for $($Config.Customer) -------------------"
    OutputLogData -category "INFO" -message "Target Flash Array: $($Config.TargetFlashArray)"
    $Config.TargetProtectionGroups|ForEach-Object {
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


Function ValidateCustomerConfig ($CustomerConfig) {
    OutputLogData -category "INFO" -message "------------ Validating Customer Config for $($CustomerConfig.Customer) -------------------"
}

Function Connect-PureFlashArray {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Array,
        [Parameter(Mandatory)]
        [PSCredential]$Credential
    )
    #$PureAdminCredential = Get-Credential -Message "Enter Admin Credential for Pure Flash Arrays"
    $Pfa = Connect-Pfa2Array -EndPoint $Array -Credential $Credential -IgnoreCertificateError
    if (!$Pfa) {   # error handling
        $ConnectError = $Error[0].Exception.Message
        OutputLogData -category "ERROR" -message "$ConnectError"
        OutputLogData -category "WARN" -message "Exiting due to invalid array credentials."
        exit
    }
    else {#...otherwise show confirmation
        OutputLogData -category "INFO" -message "Connected to $Array"
        #Get-Pfa2Array -Array $Pfa|Select-Object -Property Id,Name,Version|Format-List
        return $Pfa
    }
}

Function Submit-ProtectionGroup {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$Name,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Rest2Api]$Array,
        [Parameter(Mandatory)]
        [PSCredential]$Credential,
        [Parameter(Mandatory)]
        [ValidateSet('Target','Source')]
        [string]$PgType
    )
    # Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=ProtectionGroup
    $ProtectionGroup = Get-Pfa2ProtectionGroup -Array $Array -Name $Name
    if (!$ProtectionGroup) {   # error handling
        $AttemptError = $Error[0].Exception.Message
        OutputLogData -category "ERROR" -message "$AttemptError"
        return [int]1
    }
    elseif ($PgType -eq 'Target' -and $ProtectionGroup.isLocal) {
        OutputLogData -category "ERROR" -message "Specified $PgType PG, but this PG is a Source PG"
        return [int]2
    }
    elseif ($PgType -eq 'Source' -and (!$ProtectionGroup.isLocal)) {
        OutputLogData -category "ERROR" -message "Specified $PgType PG, but this PG is a Target PG"
        return [int]3
    }
    else {#...otherwise...
        $PgVolumeList = Invoke-Pfa2CliCommand -EndPoint $Array.ArrayName -Credential $Credential -CommandText "purepgroup listobj $($ProtectionGroup.Name) --type vol"
        OutputLogData -Category "INFO" -message "Found Protected Volumes:"
        ForEach ($PgVolume in $PgVolumeList) {
            OutputLogData -Category "INFO" -message "  Volume: $PgVolume"
        }
        $PgSnapshots = Get-Pfa2ProtectionGroupSnapshot -Array $Array -Name $ProtectionGroup.Name
        $PgLatestSnapshot = $PgSnapshots[-1]
        OutputLogData -category "INFO" -message "Found Latest Protection Group Snapshot:"
        OutputLogData -category "INFO" -message "  Snapshot Name:    $($PgLatestSnapshot.Name)"
        OutputLogData -category "INFO" -message "  Snapshot Created: $($PgLatestSnapshot.Created)"
        return $PgLatestSnapshot
    }
}

Function Submit-Snapshot {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string]$NewPgName,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Model.ModelsBase]$SourceSnapshot,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Rest2Api]$Array,
        [Parameter(Mandatory)]
        [ValidateSet('Target','Source')]
        [string]$SnapshotType
    )
    $ProtectionGroup = New-Pfa2ProtectionGroup -Array $Array -Name $NewPgName -SourceNames $SourceSnapshot.Name
    if (!$ProtectionGroup) {   # error handling
        $AttemptError = $Error[0].Exception.Message
        OutputLogData -category "ERROR" -message "$AttemptError"
        return [int]1
    }
    else {
        return $ProtectionGroup
    }
}

Function Connect-Volumes {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [string[]]$VolNames,
        [Parameter(Mandatory)]
        [System.Array]$ConfigMembers,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Rest2Api]$Array,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Model.ModelsBase]$ArrayDetails
    )
    # Initialize empty array to store Volume objects that become connected
    $ConnectedVols = @()
    $connection_counter = 0
    ForEach ($VolName in $VolNames) {
        $ConfigMembers|ForEach-Object {
            if ($_.Name.split(':')[1] -eq $VolName) {
                #Found expected match, i.e., this VolName is in customer config
                if ($_.ConnectToHosts.Count -gt 0) {
                    ForEach ($HostName in $_.ConnectToHosts) {
                        $Connection = New-Pfa2Connection -Array $Array -VolumeNames $VolName -HostNames $HostName
                        if ($Connection) {
                            $connection_counter += 1
                        }
                        else {
                            $myvarError = $Error[0].Exception.Message
                            OutputLogData -category "ERROR" -message "$myvarError"
                        }
                    }
                }
                elseif ($_.ConnectToHostGroups.Count -gt 0) {
                    ForEach ($HostGroupName in $_.ConnectToHostGroups) {
                        $Connection = New-Pfa2Connection -Array $Array -VolumeNames $VolName -HostGroupNames $HostGroupName
                        if ($Connection) {
                            $connection_counter += 1
                        }
                        else {
                            $myvarError = $Error[0].Exception.Message
                            OutputLogData -category "ERROR" -message "$myvarError"
                        }
                    }
                }
                else {
                    OutputLogData -category "WARN" -message "No command will be run because the config specifies nothing to connect to."
                }
            }
        }
        # ConnectedVol Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=Volume
    }
    if ($connection_counter -gt 0) {
        $ConnectedVol = $VolName|Get-Pfa2Volume -Array $Array
        $ConnectedVols += $ConnectedVol
    }
    if ($ConnectedVols.Count -gt 0) {
        ForEach ($ConnectedVol in $ConnectedVols) {
            $ConnectedVolPredictedNAA = CalculateVsphereNaa -Array $Array -ArrayDetails $ArrayDetails -Volume $ConnectedVol
            $ConnectedVol|Add-Member -MemberType NoteProperty -Name CalculatedVsphereNaa -Value $ConnectedVolPredictedNAA
        }
    }
    return $ConnectedVols
}


Function CalculateVsphereNaa {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Rest2Api]$Array,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Model.ModelsBase]$ArrayDetails,
        [Parameter(Mandatory)]
        [PureStorage.FlashArray.Rest.Model.ModelsBase]$Volume
    )
    $naa_designator = '6'
    $pure_assigned_ieee_oui = '24a9370'
    $array_id_first_sixteen_chars = $ArrayDetails.Id.replace('-','').Substring(0,16)
    $volume_serial_last_eight_chars = $Volume.Serial.Substring($Volume.Serial.Length - 8).ToLower()
    $calculated_naa = 'naa.' + $naa_designator + $pure_assigned_ieee_oui + $array_id_first_sixteen_chars + $volume_serial_last_eight_chars
    return $calculated_naa
}

#-----------------------------------------------------------------------------#
# Main Program                                                                #
#-----------------------------------------------------------------------------#

#$CustomerConfig Type: BaseType=System.Object, Name=PSCustomObject
$CustomerConfig = ConvertFrom-Json -InputObject (Get-Content $inputfile -Raw)
Out-CustomerConfig -Config $CustomerConfig

#PureAdminCredential Type: BaseType=System.Object, Name=PSCredential
$PureAdminCredential = Get-Credential -Message "Enter Admin Credential for Pure Flash Arrays"

#$PureFlashArray Type: BaseType=PureStorage.FlashArray.Rest.Rest2Api, Name=Rest2ApiImpl
$PureFlashArray = Connect-PureFlashArray -Array $CustomerConfig.TargetFlashArray -Credential $PureAdminCredential
#PureFlashArrayDetails Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=Arrays
$PureFlashArrayDetails = Get-Pfa2Array -Array $PureFlashArray

ForEach ($Pg in $CustomerConfig.TargetProtectionGroups) {
    OutputLogData -category "INFO" -message "Processing Target Protection Group $($Pg.Name)"
    $PgSourceArrayShortName = $Pg.Name.split(':')[0]
    $PgSourceArrayShortNamePascalCase = (Get-Culture).TextInfo.ToTitleCase(($PgSourceArrayShortName -Replace '[^0-9A-Z]', ' ')) -Replace ' '
    
    $ParamHash = @{
        Name = $Pg.Name
        PgType = "Target"
        Array = $PureFlashArray
        Credential = $PureAdminCredential
    }
    #$LatestTargetSnapshot Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=ProtectionGroupSnapshot
    $LatestTargetSnapshot = Submit-ProtectionGroup @ParamHash
    
    if ($LatestTargetSnapshot -in 1,2,3) {
        OutputLogData -category "WARN" -message "Skipping Protection Group $($Pg.Name) due to ERROR"
        continue
    }
    else {
        $myAnswer = Read-Host "Recover latest snapshot at Target Flash Array ? ([Y] to continue or [N] to skip to next PG) "
        if ($myAnswer -notin ("Y", "y")) {
            OutputLogData -category "INFO" -message "Skipping Protection Group $($Pg.Name)."
            continue
        }
        else {
            #"Command sample that could be run:"
            #'New-Pfa2ProtectionGroup -Array $($PureFlashArrayObject) -Name ' + $($CustomerConfig.Customer) + 'To' + $PgSourceArrayShortNamePascalCase + ' -SourceNames ' + $($LatestTargetSnapshot.Name) 
            $ParamHash = @{
                SnapshotType = "Target"
                SourceSnapshot = $LatestTargetSnapshot
                Array = $PureFlashArray
                NewPgName = "$($CustomerConfig.Customer)To$PgSourceArrayShortNamePascalCase"
            }
            OutputLogData -category "INFO" -message "Derived parameters to use for recovery:"
            $ParamHash|Format-List
            $myAnswer = Read-Host "Continue ? ([Y] to continue or [N] to skip to next PG) "
            if ($myAnswer -notin ("Y", "y")) {
                OutputLogData -category "INFO" -message "Skipping Protection Group $($Pg.Name)."
                continue
            }
            else {
                $NewSourceProtectionGroup = Submit-Snapshot @ParamHash
                if ($NewSourceProtectionGroup -eq 1) {
                    OutputLogData -category "WARN" -message "Snapshot recovery failed, trying next PG"
                    continue
                }
                else {
                    OutputLogData -category "INFO" -message "New source Protection Group $($NewSourceProtectionGroup.Name) details:"
                    $NewSourceProtectionGroup|Format-List
                    #$VolMembers Type: BaseType=
                    $VolMembers = Get-Pfa2VolumeProtectionGroup -Array $PureFlashArray -GroupNames $NewSourceProtectionGroup.Name
                    
                    $VolMemberNames = $VolMembers.Member.Name
                    OutputLogData -category "INFO" -message "Volumes to connect:"
                    $VolMemberNames
                    $myAnswer = Read-Host "Connect Volumes ? ([Y] to continue or [N] to skip to next PG) "
                    if ($myAnswer -notin ("Y", "y")) {
                        OutputLogData -category "INFO" -message "Skipping Protection Group $($Pg.Name)."
                        continue
                    }
                    else {
                        $ParamHash = @{
                            VolNames = $VolMemberNames
                            ConfigMembers = $Pg.Members
                            Array = $PureFlashArray
                            ArrayDetails = $PureFlashArrayDetails
                        }
                        # If all went according to plan, "$ConnectedVolumes" will be an array of Pure Volume PSObjects as returned
                        # by the command "Get-Pfa2Volume", but with one additional property added, that being the "CalculcatedVsphereNaa"
                        # that we intend to use later on when interacting with vCenter in order to match the Pure volume with a disk
                        # device in vCenter.
                        ## DEBUG ##
                        ##'Param Hash for function'
                        ##$ParamHash|Format-List
                        $ConnectedVolumes = Connect-Volumes @ParamHash
                        ForEach ($V in $ConnectedVolumes) {
                            OutputLogData -category "INFO" -message "Volumes successfully connected:"
                            $V|Format-List
                        }
                    }
                }
            }
        }
    }
}


Disconnect-Pfa2Array -Array $PureFlashArrayObject
if ($?) {OutputLogData -category "INFO" -message "Disconnected from $($CustomerConfig.TargetFlashArray)."}