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
    OutputLogData -category "INFO" -message "------------ Customer Config for $($Config.Customer) ---------------------"
    #OutputLogData -category "INFO" -message "Target Flash Array: $($Config.TargetFlashArray)"
    $Config.ProtectionGroups|ForEach-Object {
        OutputLogData -category "INFO" -message "Protection Group: $($_.PgName)"
        OutputLogData -category "INFO" -message "  Source Flash Array: $($_.SourceFaName)"
        OutputLogData -category "INFO" -message "  Target Flash Array: $($_.TargetFaName)"
        $_.PgVolumes|ForEach-Object {
            OutputLogData -category "INFO" -message "  Protected Volume: $($_.VolName)"

            $_.TargetHosts|ForEach-Object {
                OutputLogData -category "INFO" -message "    Connect to Host: $($_)"
            }
            $_.TargetHostGroups|ForEach-Object {
                OutputLogData -category "INFO" -message "    Connect to HostGroup: $($_)"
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
    #$PureAdminCredential = Get-Credential -Message "Enter Admin credentials for Array $Array"
    $Pfa = Connect-Pfa2Array -EndPoint $Array -Credential $Credential -IgnoreCertificateError
    if (!$Pfa) {   # error handling
        $ConnectError = $Error[0].Exception.Message
        OutputLogData -category "ERROR" -message "$ConnectError"
        #OutputLogData -category "WARN" -message "Exiting due to invalid array credentials."
        #exit
        return [int]1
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
        [PSCredential]$Credential
    )
    # Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=ProtectionGroup
    $ProtectionGroup = Get-Pfa2ProtectionGroup -Array $Array -Name $Name
    if (!$ProtectionGroup) {   # error handling
        $AttemptError = $Error[0].Exception.Message
        OutputLogData -category "ERROR" -message "$AttemptError"
        return [int]1
    }
    elseif ($ProtectionGroup.isLocal) {
        OutputLogData -category "ERROR" -message "Expected a Target PG, but this is a Source PG"
        return [int]2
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
        [PureStorage.FlashArray.Rest.Rest2Api]$Array
    )
    $ProtectionGroup = Get-Pfa2ProtectionGroup -Array $Array -Name $NewPgName
    if ($ProtectionGroup) {
        OutputLogData -category "WARN" -message "Protection Group $NewPgName already exists at $($Array.ArrayName)"
        $myAnswer = Read-Host "Treat it as if just recovered ? ([Y] to continue or [N] to skip to next PG) "
        if ($myAnswer -notin ("Y", "y")) {
            return [int]2
        }
        else {
            return $ProtectionGroup
        }
    }
    else {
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
            #if ($_.VolName.split(':')[1] -eq $VolName) {
            if ($_.VolName -eq $VolName) {
                #Found expected match, i.e., this VolName is in customer config
                if ($_.TargetHosts.Count -gt 0) {
                    ForEach ($HostName in $_.TargetHosts) {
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
                elseif ($_.TargetHostGroups.Count -gt 0) {
                    ForEach ($HostGroupName in $_.TargetHostGroups) {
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

Function Connect-Volumes2 {
    [CmdletBinding()]
    param (
        #[Parameter(Mandatory)]
        #[string[]]$VolNames,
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
    #ForEach ($VolName in $VolNames) {
        $ConfigMembers|ForEach-Object {
            #if ($_.VolName.split(':')[1] -eq $VolName) {
            #if ($_.VolName -eq $VolName) {
                #Found expected match, i.e., this VolName is in customer config
                if ($_.TargetHosts.Count -gt 0) {
                    ForEach ($HostName in $_.TargetHosts) {
                        $Connection = New-Pfa2Connection -Array $Array -VolumeNames $_.VolName -HostNames $HostName
                        if ($Connection) {
                            $connection_counter += 1
                        }
                        else {
                            $myvarError = $Error[0].Exception.Message
                            OutputLogData -category "ERROR" -message "$myvarError"
                        }
                    }
                }
                elseif ($_.TargetHostGroups.Count -gt 0) {
                    ForEach ($HostGroupName in $_.TargetHostGroups) {
                        $Connection = New-Pfa2Connection -Array $Array -VolumeNames $_.VolName -HostGroupNames $HostGroupName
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
            #}
        }
        # ConnectedVol Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=Volume
    #}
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

$myvarDivider = "---------------------------------------------------------------------"
#$CustomerConfig Type: BaseType=System.Object, Name=PSCustomObject
$CustomerConfig = ConvertFrom-Json -InputObject (Get-Content $inputfile -Raw)
Out-CustomerConfig -Config $CustomerConfig


#PureAdminCredential Type: BaseType=System.Object, Name=PSCredential
#$PureAdminCredential = Get-Credential -Message "Enter Admin Credential for Pure Flash Arrays"


$VerifiedPgs = @()
$VerifiedPg = [PSCustomOBject]@{}

ForEach ($Pg in $CustomerConfig.ProtectionGroups) {
    $VerifiedPg = $Pg
    $TargetPgName = $Pg.SourceFaName + ':' + $Pg.PgName
    OutputLogData -category "INFO" -message ""
    OutputLogData -category "INFO" -message $myvarDivider
    OutputLogData -category "INFO" -message "Processing Target Protection Group $TargetPgName"
    #$PureFlashArrayRest Type: BaseType=PureStorage.FlashArray.Rest.Rest2Api, Name=Rest2ApiImpl
    if (!$PureAdminCredential) {
        $PureAdminCredential = Get-Credential -Message "Enter Admin credentials for Array $($Pg.TargetFaName) :"
    }
    $PureFlashArrayRest = Connect-PureFlashArray -Array $Pg.TargetFaFqdn -Credential $PureAdminCredential
    if ($PureFlashArrayRest -eq 1) {
        OutputLogData -category "WARN" -message "Skipping Target Protection Group $TargetPgName - unable to Connect to Target Array"
        continue
    }
    else {
        $VerifiedPg|Add-Member -Name "PgPureFlashArrayRest" -Value $PureFlashArrayRest -MemberType NoteProperty
    }
    #PureFlashArrayDetails Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=Arrays
    $PureFlashArrayDetails = Get-Pfa2Array -Array $PureFlashArray
    $VerifiedPg|Add-Member -Name "PgPureFlashArrayDetails" -Value $PureFlashArrayDetails -MemberType NoteProperty
    #$PgSourceArrayShortName = $Pg.PgName.split(':')[0]
    $PgSourceFaNamePascalCase = (Get-Culture).TextInfo.ToTitleCase(($($Pg.SourceFaName) -Replace '[^0-9A-Z]', ' ')) -Replace ' '
    
    $ParamHash = @{
        Name = $TargetPgName
        Array = $PureFlashArrayRest
        Credential = $PureAdminCredential
    }
    #$LatestTargetSnapshot Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=ProtectionGroupSnapshot
    $LatestTargetSnapshot = Submit-ProtectionGroup @ParamHash
    
    if ($LatestTargetSnapshot -in 1,2) {
        OutputLogData -category "WARN" -message "Skipping Target Protection Group $TargetPgName due to ERROR"
        continue
    }
    else {
        $VerifiedPg|Add-Member -Name "PgLatestTargetSnapshot" -Value $LatestTargetSnapshot -MemberType NoteProperty
        #$Pg|Format-List
        $VerifiedPgs += $VerifiedPg
    }
}
OutputLogData -category "INFO" -message ""
OutputLogData -category "INFO" -message $myvarDivider
OutputLogData -category "INFO" -message "Verified Protection Groups ready for recovery:"
$VerifiedPgs|Format-List
#$CustomerConfig.ProtectionGroups|Format-List

# Maybe do this:
$RecoveredPgs = @()
$RecoveredPg = [PSCustomOBject]@{}

ForEach ($Pg in $VerifiedPgs) {
    $TargetPgName = $Pg.SourceFaName + ':' + $Pg.PgName
    $PgSourceFaNamePascalCase = (Get-Culture).TextInfo.ToTitleCase(($($Pg.SourceFaName) -Replace '[^0-9A-Z]', ' ')) -Replace ' '
    #####
    # Here, need to consider fresh connection to array, or just check if already have one so as not to keep doing that over and over.
    # Actually, maybe not.  We should be able to specify the PureFlashArrayRest param now tied to this Pg object.
    ####

    $ParamHash = @{
        SourceSnapshot = $Pg.PgLatestTargetSnapshot
        #Array = $PureFlashArrayRest
        Array = $Pg.PgPureFlashArrayRest
        NewPgName = "$($CustomerConfig.Customer)To$PgSourceFaNamePascalCase"
    }
    OutputLogData -category "INFO" -message "Derived parameters to use for recovery:"
    $ParamHash|Format-List
    $myAnswer = Read-Host "Continue ? ([Y] to continue or [N] to skip to next PG) "
    if ($myAnswer -notin ("Y", "y")) {
        OutputLogData -category "INFO" -message "Skipping Target Protection Group $TargetPgName."
        continue
    }
    else {
        $NewSourceProtectionGroup = Submit-Snapshot @ParamHash
        if ($NewSourceProtectionGroup -eq 1) {
            OutputLogData -category "WARN" -message "Snapshot recovery failed, trying next PG"
            continue
        }
        elseif ($NewSourceProtectionGroup -eq 2) {
            OutputLogData -category "WARN" -message "New source Protection Group $($NewSourceProtectionGroup.Name) already exists and will be skipped."
            continue
        }
        else {
            OutputLogData -category "INFO" -message "New source Protection Group $($NewSourceProtectionGroup.Name) details:"
            $NewSourceProtectionGroup|Format-List
            
            #$VolMembers Type: BaseType=
            $VolMembers = Get-Pfa2VolumeProtectionGroup -Array $PureFlashArrayRest -GroupNames $NewSourceProtectionGroup.Name
            ForEach ($Vol in $Pg.PgVolumes) {
                $VolMembers.Member|Add-Member -Name TargetHosts -Value $Vol.TargetHosts -MemberType NoteProperty
                $VolMembers.Member|Add-Member -Name TargetHostGroups -Value $Vol.TargetHostGroups -MemberType NoteProperty
            }

            
            #$NewSourceProtectionGroup|Add-Member -Name Volumes -Value $VolMembers -MemberType NoteProperty
            # This basically creates a copy of $Pg, but excluding the "PgLatestTargetSnapshot" property.
            $RecoveredPg = $Pg|Select-Object * -ExcludeProperty PgLatestTargetSnapshot
            $RecoveredPg.PgName = $NewSourceProtectionGroup.Name
            $RecoveredPg.SourceFaName = $Pg.TargetFaName
            $RecoveredPg.SourceFaFqdn = $Pg.TargetFaFqdn
            $RecoveredPg.TargetFaName = $Pg.SourceFaName
            $RecoveredPg.TargetFaFqdn  =$Pg.SourceFaFqdn

            #$RecoveredPg|Add-Member -Name PgName -Value $NewSourceProtectionGroup.Name -MemberType NoteProperty
            #$RecoveredPg|Add-Member -Name SourceFaName -MemberType NoteProperty -Value $Pg.TargetFaName
            #$RecoveredPg|Add-Member -Name SourceFaFqdn -MemberType NoteProperty -Value $Pg.TargetFaFqdn

            #$RecoveredPgs += $NewSourceProtectionGroup
            $RecoveredPgs += $RecoveredPg
        }
    }
}

OutputLogData -category "INFO" -message "Recovered Protection Groups details:"
$RecoveredPgs|Format-List


$ConnectedPgs = @()
$ConnectedPg = [PSCustomOBject]@{}

ForEach ($Pg in $RecoveredPgs) {
    $ConnectedPg = $Pg
    #$VolMemberNames = $VolMembers.Member.Name
    $VolMemberNames = $Pg.PgVolumes.VolName
    OutputLogData -category "INFO" -message "Volumes to connect:"
    $VolMemberNames
    $myAnswer = Read-Host "Connect Volumes ? ([Y] to continue or [N] to skip to next PG) "
    if ($myAnswer -notin ("Y", "y")) {
        OutputLogData -category "INFO" -message "Skipping Target Protection Group $TargetPgName."
        continue
    }
    else {
        $ParamHash = @{
            #VolNames = $VolMemberNames
            #ConfigMembers = $Pg.PgVolumes
            #ConfigMembers = $ConfigMembersParam
            ConfigMembers = $Pg.PgVolumes
            #Array = $PureFlashArrayRest
            #Array = $ArrayParam
            Array = $Pg.PgPureFlashArrayRest
            ArrayDetails = $Pg.PgPureFlashArrayDetails
        }
        # If all went according to plan, "$ConnectedVolumes" will be an array of Pure Volume PSObjects as returned
        # by the command "Get-Pfa2Volume", but with one additional property added, that being the "CalculcatedVsphereNaa"
        # that we intend to use later on when interacting with vCenter in order to match the Pure volume with a disk
        # device in vCenter.
        ## DEBUG ##
        #'Param Hash for function'
        #$ParamHash|Format-List
        #$ConnectedVolumes = "A","B","C"
        $ConnectedVolumes = Connect-Volumes2 @ParamHash
        if ($ConnectedVolumes) {
            ForEach ($V in $ConnectedVolumes) {
                OutputLogData -category "INFO" -message "Volumes successfully connected:"
                $V|Format-List
            }
            $ConnectedPg|Add-Member -Name ConnectedPgVolumes -MemberType NoteProperty -Value $ConnectedVolumes
            $ConnectedPgs += $ConnectedPg
        }
        else {
            OutputLogData -category "WARN" -message "No Volumes successfully connected for Protection Group $($PG.PgName)."
        }
    }
}
if ($ConnectedPgs) {
    OutputLogData -category "INFO" -message "Connected Protection Groups details:"
    $ConnectedPgs|Format-List
}



ForEach ($ArrayRest in $VerifiedPgs.PgPureFlashArrayRest) {
    OutputLogData -category "INFO" -message "Disconnecting from $($ArrayRest.ArrayName)..."
    Disconnect-Pfa2Array -Array $ArrayRest
    if ($?) {OutputLogData -category "INFO" -message "...Disconnected Successfully."}
}