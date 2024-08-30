<#
.SYNOPSIS
1. Recover Pure Flash Array Protection Groups at the target site.
2. Connect, resignature, and mount datastore volumes recovered from latest snapshot.
3. Search for and register any VMs found in the datastore(s).
.DESCRIPTION
This script facilitates the recovery at the target site for a customer paying for DR capability.
A DR customer will have dedicated VMware datastores, backed by Pure Storage volumes that are members
of a Pure Protection Group configured for the customer, with a periodic snapshot/replication schedule
for replication to the target site.

A configuration file in json format describes a given customer configuration and serves as input to
this script.  The script will perform the following steps:

1.  Display the configuration.
2.  Connect to the target Flash Array and display the most recent snapshots available for recovery.
3.  Recover each protection group at the target site.
4.  Connect recovered volumes to the correct Pure Host Group representing a VMware HA cluster.
5.  Connect to the target vCenter - and for each connected volume:
    a.  Select an appropriate ESXi host to carry out operations.
    b.  Rescan HBAs if necessary to positively ID the newly connected volume.
    c.  Resignature the volume and mount as a datastore for all cluster hosts.
    d.  Browse the datastore and register all VMs found in the datastore.
    e.  Give the user the option of either preserving all VMs bios.uuid, or generating new.

.PARAMETER log
Specifies that you want the output messages to be written in a log file as well as on the screen.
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
Requires: Pure Storage Powershell SDK2 2.16.12.0 (minimum version)
Requires: VMware.PowerCLI 13.0.0 build 20829139 (tested/built using this version)
Requires: The Pure Storage SDK2 requires these minimum PowerShell Versions:
          - Windows 10,11 - 5.1.17134.858
          - Windows Server 2022 - 5.1.20438.320
          - Windows Server 2019 - 5.1.17763.1007
          - Windows Server 2016 - 5.1.14393.3471
#>

# Minimum requirements for this script to execute.
#Requires -Version 5.1
#Requires -Modules VMware.VimAutomation.Core
#Requires -Modules @{ ModuleName="PureStoragePowerShellSDK2"; ModuleVersion="2.16.12.0" } 

#-----------------------------------------------------------------------------#
# Parameters and Initial Setup                                                #
#-----------------------------------------------------------------------------#

# Parse Command Line
# The "Param" block must be the first line of the script, period.
Param
(
[parameter(mandatory = $false)] [switch]$log,
[parameter(mandatory = $true)] [string]$inputfile
)



#-----------------------------------------------------------------------------#
# Main Functions                                                              #
#-----------------------------------------------------------------------------#

Function date_time() {
    return (Get-Date -UFormat "%Y-%m-%d_%I-%M-%S_%p").tostring()
}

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
.PARAMETER category
This the category of message being outputed. If you want color coding, use either "INFO", "WARN", "ERROR" or "SUM".
.PARAMETER message
This is the actual message you want to display.
.EXAMPLE
PS> OutputLogData -category "ERROR" -message "Input File does not exist."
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
    OutputLogData -category "INFO" -message "Target vCenter: $($Config.TargetVcenterFqdn)"
    $Config.ProtectionGroups|ForEach-Object {
        OutputLogData -category "INFO" -message "Protection Group: $($_.PgName)"
        OutputLogData -category "INFO" -message "  Source Flash Array: $($_.SourceFaName)"
        OutputLogData -category "INFO" -message "  Target Flash Array: $($_.TargetFaName)"
        $_.PgVolumes|ForEach-Object {
            OutputLogData -category "INFO" -message "  Protected Volume: $($_.VolName)"
            OutputLogData -category "INFO" -message "    Connect to PureHostGroup: $($_.PureHostGroup)"
            OutputLogData -category "INFO" -message "    Related vCenter HA Cluster: $($_.VcenterHaClus)"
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
        # ----------------------------------------------------------------------------------------------------------------#
        # The next 5 lines commented out as of 8-30-2024 because a recent update of Purity OS to 6.5.7 seems to have
        # broken "Invoke-Pfa2CliCommand" cmdlet, which under the hood relies upon a .NET ssh library.  Some incompatibility
        # has been introduced, and due to be fixed in a future Purity OS 6.5.x release ref Pure CS0754181. This issue
        # exists with not only the 2.16.12 version but also the latest 2.26.70 versions of the PureStoragePowerShellSDK2.
        # The only functional loss is the display of the volumes being protected by the protection group, but at the
        # remote array.  This is the only way to show those at the remote array prior to actually recovering the PG there.
        #$PgVolumeListing = Invoke-Pfa2CliCommand -EndPoint $Array.ArrayName -Credential $Credential -CommandText "purepgroup listobj $($ProtectionGroup.Name) --type vol"
        #OutputLogData -Category "INFO" -message "Found Protected Volumes:"
        #ForEach ($vol in ($PgVolumeListing.split()|Select-Object -SkipLast 1)) {
        #    OutputLogData -Category "INFO" -message "  Volume: $vol"
        #}
        #-----------------------------------------------------------------------------------------------------------------#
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
    #Force silence on error as this is just a test and don't want to un-necessarily alarm anyone with all the red
    #error text.
    $ProtectionGroup = Get-Pfa2ProtectionGroup -Array $Array -Name $NewPgName -ErrorAction SilentlyContinue
    if ($ProtectionGroup) {
        OutputLogData -category "WARN" -message "Protection Group [$NewPgName] already exists at [$($Array.ArrayName)]"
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
    $ConfigMembers|ForEach-Object {
        $connection_counter = 0
        $ExistingConn = Get-Pfa2Connection -Array $Array -VolumeNames $_.VolName -HostGroupNames $_.PureHostGroup
        if (!$ExistingConn) {
            Start-Sleep -s 20
            write-host "$($_.VolName)"
            $myAnswer = Read-Host "Continue ? ([Y] to continue or [N] to abort the mission if this looks weird.) "
            if ($myAnswer -notin ("Y", "y")) {exit}
            $Connection = New-Pfa2Connection -Array $Array -VolumeNames $_.VolName -HostGroupNames $_.PureHostGroup
        }
        else {
            OutputLogData -category "WARN" -message "Volume [$($_.VolName)] already connected to Pure Host Group [$($_.PureHostGroup)] at [$($Array.ArrayName)]"
            OutputLogData -category "WARN" -message "This connection will be treated as if it were just made."
            Start-Sleep -Seconds 5 #Just give user a chance to digest above warning.
            $Connection = $ExistingConn
        }
        if ($Connection) {
            $connection_counter += 1
        }
        else {
            $myvarError = $Error[0].Exception.Message
            OutputLogData -category "ERROR" -message "$myvarError"
        }
        if ($connection_counter -gt 0) {
            $ConnectedVol = $_.VolName|Get-Pfa2Volume -Array $Array
            $ConnectedVol|Add-Member -MemberType NoteProperty -Name VcenterHaClus -Value $_.VcenterHaClus
            $ConnectedVol|Add-Member -MemberType NoteProperty -Name PureHostGroup -Value $_.PureHostGroup
            $ConnectedVols += $ConnectedVol
        }
    }
    # ConnectedVol Type: BaseType=PureStorage.FlashArray.Rest.Model.ModelsBase, Name=Volume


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
$myvarOutputLogFile = "PureRecovery-" + (date_time) + ".log"
$myvarDivider = "----------------------------------------------------------------------------"

# Here, specify the string to be prepended to an existing source PG name to create any new
# Protection Group created in the remote site Pure FlashArray when recovery occurs.
# For example:
# SITE1PURE02-SITE2PURE02-PG00-PGTEST becomes RECOVERED-SITE1PURE02-SITE2PURE02-PG00-PGTEST
$myvarRecoveredPgPrefix = "RECOVERED-"

# This script is typically executed by someone with admin level privileges in both
# a Pure Flash Array and vCenter.  We do not want the default ErrorActionPreference of
# "Continue" in play here.  Set this to "Stop".
$ErrorActionPreference = "Stop"


# This will minimize those incredibly annoying and verbose certificate warnings we
# always get because our vCenter instances are using self-signed certs.
Set-PowerCLIConfiguration -InvalidCertificateAction Ignore -Scope Session -Confirm:$false|Out-Null

# This will suppress VMware Customer Experience Improvement Program information and set
# up to not participate in it.
Set-PowerCLIConfiguration -ParticipateInCEIP $False -Scope Session -Confirm:$False|Out-Null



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
#$VerifiedPgs|Format-List
$VerifiedPgs|Select-Object -Property PgName,SourceFaName,SourceFaFqdn,TargetFaName,TargetFaFqdn,PgVolumes,PgLatestTargetSnapshot|Format-List

# Maybe do this:
$RecoveredPgs = @()
$RecoveredPg = [PSCustomOBject]@{}

ForEach ($Pg in $VerifiedPgs) {
    $TargetPgName = $Pg.SourceFaName + ':' + $Pg.PgName

    $ParamHash = @{
        SourceSnapshot = $Pg.PgLatestTargetSnapshot
        Array = $Pg.PgPureFlashArrayRest
        NewPgName = "$myvarRecoveredPgPrefix$($Pg.PgName)"
    }

    OutputLogData -category "INFO" -message "Derived parameters to use for PG recovery:"
    $ParamHash|Format-List
    $myAnswer = Read-Host "Continue ? ([Y] to continue or [N] to skip to next PG) "
    if ($myAnswer -notin ("Y", "y")) {
        OutputLogData -category "INFO" -message "Skipping Target Protection Group [$TargetPgName]."
        continue
    }
    else {
        $NewSourceProtectionGroup = Submit-Snapshot @ParamHash
        if ($NewSourceProtectionGroup -eq 1) {
            OutputLogData -category "WARN" -message "Snapshot recovery failed, trying next PG"
            continue
        }
        elseif ($NewSourceProtectionGroup -eq 2) {
            OutputLogData -category "WARN" -message "New source Protection Group [$($NewSourceProtectionGroup.Name)] already exists and will be skipped."
            continue
        }
        else {
            OutputLogData -category "INFO" -message "New source Protection Group [$($NewSourceProtectionGroup.Name)] details:"
            $NewSourceProtectionGroup|Format-List
            
            #$VolMembers Type: BaseType=
            $VolMembers = Get-Pfa2VolumeProtectionGroup -Array $PureFlashArrayRest -GroupNames $NewSourceProtectionGroup.Name
            ForEach ($Vol in $Pg.PgVolumes) {
                ForEach ($MemberVolume in $VolMembers) {
                    if ($Vol.VolName -eq $MemberVolume.Member.Name) {
                        $MemberVolume.Member|Add-Member -Name PureHostGroup -Value $Vol.PureHostGroup -MemberType NoteProperty
                        $MemberVolume.Member|Add-Member -Name VcenterHaClus -Value $Vol.VcenterHaClus -MemberType NoteProperty
                    }
                }
            }

            # This basically creates a copy of $Pg, but excluding the "PgLatestTargetSnapshot" property.
            $RecoveredPg = $Pg|Select-Object * -ExcludeProperty PgLatestTargetSnapshot
            $RecoveredPg.PgName = $NewSourceProtectionGroup.Name
            $RecoveredPg.SourceFaName = $Pg.TargetFaName
            $RecoveredPg.SourceFaFqdn = $Pg.TargetFaFqdn
            $RecoveredPg.TargetFaName = $Pg.SourceFaName
            $RecoveredPg.TargetFaFqdn  =$Pg.SourceFaFqdn

            $RecoveredPgs += $RecoveredPg
        }
    }
}

if ($RecoveredPgs.Count -eq 0) {
    OutputLogData -category "INFO" -message "No Protection Groups recovered - so exiting..."
    ForEach ($ArrayRest in $VerifiedPgs.PgPureFlashArrayRest) {
        OutputLogData -category "INFO" -message "Disconnecting from $($ArrayRest.ArrayName)..."
        Disconnect-Pfa2Array -Array $ArrayRest
        if ($?) {OutputLogData -category "INFO" -message "...Disconnected Successfully."}
    }
    exit
}
OutputLogData -category "INFO" -message "Recovered Protection Groups details:"
#$RecoveredPgs|Format-List
$RecoveredPgs|Select-Object -Property PgName,SourceFaName,SourceFaFqdn,TargetFaName,TargetFaFqdn,PgVolumes|Format-List


$ConnectedPgs = @()
$ConnectedPg = [PSCustomOBject]@{}

ForEach ($Pg in $RecoveredPgs) {
    $ConnectedPg = $Pg
    #$VolMemberNames = $VolMembers.Member.Name
    $VolMemberNames = $Pg.PgVolumes.VolName
    OutputLogData -category "INFO" -message "Volumes to connect for Protection Group [$($Pg.PgName)]:"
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
        # by the command "Get-Pfa2Volume", but with one additional property added, that being the "CalculatedVsphereNaa"
        # that we intend to use later on when interacting with vCenter in order to match the Pure volume with a disk
        # device in vCenter.
        ## DEBUG ##
        #'Param Hash for function'
        #$ParamHash|Format-List
        #$ConnectedVolumes = "A","B","C"
        $ConnectedVolumes = Connect-Volumes @ParamHash
        if ($ConnectedVolumes) {
            ForEach ($V in $ConnectedVolumes) {
                OutputLogData -category "INFO" -message "Volumes successfully connected for Protection Group [$($Pg.PgName)]:"
                #$V|Format-List
                $V|Select-Object -Property VcenterHaClus,PureHostGroup,CalculatedVsphereNaa,Name,ConnectionCount,Created,Serial,Source|Format-List
            }
            $ConnectedPg|Add-Member -Name ConnectedPgVolumes -MemberType NoteProperty -Value $ConnectedVolumes
            $ConnectedPgs += $ConnectedPg
        }
        else {
            OutputLogData -category "WARN" -message "No Volumes successfully connected for Protection Group $($Pg.PgName)."
        }
    }
}

if ($ConnectedPgs.Count -eq 0) {
    OutputLogData -category "INFO" -message "No Recovered Protection Groups connected - so exiting..."
    ForEach ($ArrayRest in $VerifiedPgs.PgPureFlashArrayRest) {
        OutputLogData -category "INFO" -message "Disconnecting from $($ArrayRest.ArrayName)..."
        Disconnect-Pfa2Array -Array $ArrayRest
        if ($?) {OutputLogData -category "INFO" -message "...Disconnected Successfully."}
    }
    exit
}

OutputLogData -category "INFO" -message "Connected Protection Groups details:"
#$ConnectedPgs|Format-List
$ConnectedPgs|Select-Object -Property PgName,SourceFaName,SourceFaFqdn,TargetFaName,TargetFaFqdn,PgVolumes,ConnectedPgVolumes|Format-List


OutputLogData -category "INFO" -message $myvarDivider
OutputLogData -category "INFO" -message "------------- Pure ops complete, now switching to vCenter -------------------"
OutputLogData -category "INFO" -message $myvarDivider
OutputLogData -category "INFO" -message "Credentials will be requested to sign into the target vCenter.  Once authenticated,
                           for each connected protection group's connected volumes, several verification steps
                           will be performed and if passed then the volume will be re-signatured and mounted as
                           a vmfs datastore for all active hosts in the related vCenter HA cluster.`n"

$myAnswer = Read-Host "Press [Y] to continue or [N] to exit the program "
if ($myAnswer -notin ("Y", "y")) {
    ForEach ($ArrayRest in $VerifiedPgs.PgPureFlashArrayRest) {
        OutputLogData -category "INFO" -message "Disconnecting from $($ArrayRest.ArrayName)..."
        Disconnect-Pfa2Array -Array $ArrayRest
        if ($?) {OutputLogData -category "INFO" -message "...Disconnected Successfully."}
    }
    exit
}

$vCenterAdminCred = Get-Credential -Message "Enter credentials with admin rights in vCenter $($CustomerConfig.TargetVcenterFqdn) :"

# Must connect to vCenter here:
OutputLogData -category "INFO" -message "Connecting to vCenter $($CustomerConfig.TargetVcenterFqdn) ..."
$vCenterObject = Connect-VIServer -Server $($CustomerConfig.TargetVcenterFqdn) -Credential $vCenterAdminCred
if (!$vCenterObject)
{   # error handling
    $myvarError = $Error[0].Exception.Message
    OutputLogData -category "ERROR" -message "$myvarError"
    exit
}
else #...otherwise show confirmation
{
    OutputLogData -category "INFO" -message "Connected."
}

$ResigVols = @()
ForEach ($Pg in $ConnectedPgs) {
    OutputLogData -category "INFO" -message "Processing Connected Protection Group [$($Pg.PgName)]..."
    ForEach ($ConnectedVol in $Pg.ConnectedPgVolumes) {
        $ResigVol = [PSCustomObject]@{}   ###  NEW  ###
        OutputLogData -category "INFO" -message "Processing Connected Volume [$($ConnectedVol.Name)]..."
        if ($ConnectedVol.Name -in $Pg.PgVolumes.VolName) {
            $Cluster = Get-Cluster -Name $ConnectedVol.VcenterHaClus -ErrorAction Stop
            $ClusterHosts = $Cluster|Get-VMHost|Where-Object {($_.ConnectionState -eq 'Connected')}
            $PureHosts = Get-Pfa2HostHostGroup -GroupNames $ConnectedVol.PureHostGroup
            $ClusterHosts|ForEach-Object {
                $ClusterHost = $_
                if ($ClusterHost.Name.split('.')[0].ToLower() -notin $PureHosts.Member.Name.split('.').ToLower()) {
                    OutputLogData -category "WARN" -message "VMware Host $($ClusterHost.Name) not found in Pure Host Group $($ConnectedVol.PureHostGroup)"
                    OutputLogData -category "WARN" -message "The implication is that $($ClusterHost.Name) may not have access to the Pure Volume $($ConnectedVol.Name)"
                }
                else {
                    $Esx = $ClusterHost
                }
            }
            OutputLogData -category "INFO" -message "Details for ESX host that will be used for operations for HA Cluster [$($Cluster.Name)] :"
            $Esx|Select-Object Name,ConnectionState,Model,Parent|Format-List

            # Here, we don't blindly rescan all HBA's on all ESX hosts that are members of the VMware HA cluster/Pure Host Group pairing
            # that we are currently working with.  Why ?  It is a costly operation, and depending on the sequence of events and also timing
            # (could be other storage-related operations going on in vCenter that may have already rescanned), we might find that all of
            # the ESX hosts are already aware of the storage device that may or may not have just been presented from Pure.  Here, leverage
            # PowerCLI to check and see if our chosen ESX host for operations already sees a device whose CanonicalName property matches
            # our Connected Volume's CalculatedVsphereNaa property.  If so, we'll skip the rescan of all HBA's of every host.  If not,
            # we'll perform that operation, sleep 5 seconds, then re-confirm visibility before moving on.

            $expectedLunObj = $Esx|Get-ScsiLun|Where-Object {$_.LunType -eq "disk" -and $_.Vendor -eq "PURE" -and $_.CanonicalName -eq "$($ConnectedVol.CalculatedVsphereNaa)"}|Select-Object -Property CanonicalName,CapacityGB,Vendor,LunType,Model
            if ($null -eq $expectedLunObj) {
                OutputLogData -category "INFO" -message "Connected Volume not detected - will now rescan HBA's on all hosts in HA Cluster [$($Cluster.Name)]."
                OutputLogData -category "INFO" -message "The rescan operation may take several minutes depending on time-of-day and number of hosts..."
                Start-Sleep -s 10
                $Cluster|Get-VMHost|Get-VMHostStorage -RescanAllHba -ErrorAction Stop|ForEach-Object {Write-Host "$($_.VMHost)  --scanned"}  # This may take several minutes to complete...
                Start-Sleep -s 5  # Sleep 5 seconds prior to next test attempt...
                $expectedLunObj = $Esx|Get-ScsiLun|Where-Object {$_.LunType -eq "disk" -and $_.Vendor -eq "PURE" -and $_.CanonicalName -eq "$($ConnectedVol.CalculatedVsphereNaa)"}|Select-Object -Property CanonicalName,CapacityGB,Vendor,LunType,Model
            }

            # Now check...
            if ($null -eq $expectedLunObj) {
                OutputLogData -category "ERROR" -message "Unable to positively ID the Connected Volume based on Canonical Name, so skipping this Connected Volume."
                continue # continue on with next iteration of innermost loop, which is $Pg.ConnectedPgVolumes.
            }
            else {
                # This approach might need revision.  All we know at this point is that the connected volume is visible from
                # this one host we've chosen to use.  We are assuming if visible from this one it is already visible from all
                # other hosts in the cluster as well.  Chances are it is, but...
                OutputLogData -category "INFO" -message "Connected Volume detected by ESX host [$($Esx.Name)]."
                $hostStorage = Get-View -ID $Esx.ExtensionData.ConfigManager.StorageSystem
                
                # Days are long gone by where we would have multiple extents, so only include volumes with an Extent
                # Count equal to 1, period.
                OutputLogData -category "INFO" -message "Will now query [$($Esx.Name)] host storage for an unresolved VMFS volume on the Connected Volume."
                OutputLogData -category "INFO" -message "The query operation may take 30-120 seconds depending on time-of-day..."
                $volToResignature = $hostStorage.QueryUnresolvedVmfsVolume()|Where-Object {
                    $_.Extent.Count -eq 1 -and `
                    $_.Extent[0].Device.DiskName -eq $ConnectedVol.CalculatedVsphereNaa -and `
                    $_.ResolveStatus.Resolvable -eq $True
                } -ErrorAction Stop # This may take 30-120 secs to return....
                
                if ($null -eq $volToResignature) {
                    OutputLogData -category "WARN" -message "There is no resolvable, unresolved VMFS volume on Connected Pure Volume [$($ConnectedVol.Name)]."
                    $ExistingMatchedDs = $Esx|Get-Datastore|Where-Object {$_.ExtensionData.Info.Vmfs.Extent.DiskName -eq $expectedLunObj.CanonicalName}
                    if ($null -ne $ExistingMatchedDs) {
                        OutputLogData -category "WARN" -message "Found an existing mounted Datastore with name [$($ExistingMatchedDs.Name)] backed by this volume."
                        $myAnswer = Read-Host "Treat it as if just mounted ? ([Y] to continue or [N] to skip to next Connected Volume) "
                        if ($myAnswer -notin ("Y", "y")) {
                            OutputLogData -category "INFO" -message "User chose to skip existing mounted Datastore."
                        }
                        else {
                            $ResigVol|Add-Member -Name VolName -MemberType NoteProperty -Value $ConnectedVol.Name
                            $ResigVol|Add-Member -Name EsxHost -MemberType NoteProperty -Value $Esx
                            $ResigVol|Add-Member -Name DsName -MemberType NoteProperty -Value $ExistingMatchedDs.Name
                            $ResigVols += $ResigVol    
                        }
                    }
                    else {
                        OutputLogData -category "INFO" -message "Did not find any existing mounted Datastore backed by this volume."
                    }                    
                }
                else {
                    OutputLogData -category "INFO" -message "Found an unresolved VMFS volume on Connected Pure Volume [$($ConnectedVol.Name)]."
                    $esxCli = $Esx|Get-EsxCli -V2 -ErrorAction Stop  # Get handle to EsxCli
                    $resigArgs = $esxCli.storage.vmfs.snapshot.resignature.createargs()
                    $resigArgs.volumelabel = $volToResignature.VmfsLabel
                    OutputLogData -category "INFO" -message "Volume to be resignatured and resignature operation arguments :"
                    $volToResignature|Format-List
                    $resigArgs
                    $myAnswer = Read-Host "Press [Y] to resignature the above VMFS Volume with Label [$($volToResignature.VmfsLabel)], or [N] to skip the resignature operation "
                    if ($myAnswer -in ("Y", "y")) {
                        ##$esxCli.storage.vmfs.snapshot.resignature.invoke($resigArgs)|Out-Null
                        $esxCli.storage.vmfs.snapshot.resignature.invoke($resigArgs)  # The only output will be "true".
                        Start-sleep -s 15
                        OutputLogData -category "INFO" -message "Resignature of VMFS Volume successful."
                        OutputLogData -category "INFO" -message "A VMFS rescan of all hosts in HA Cluster [$($Cluster.Name)] is required so all hosts will mount VMFS datastore."
                        OutputLogData -category "INFO" -message "The rescan operation may take several minutes depending on time-of-day and number of hosts..."
                        # RescanVMFS for all Cluster hosts.  Any host with access to the device will mount the datastore.
                        # Each host scanned will be displayed as its scan completes - which serves as a primitive progress indicator.
                        $Cluster|Get-VMHost|Get-VMHostStorage -RescanVMFS -ErrorAction Stop|ForEach-Object {Write-Host "$($_.VMHost)  --scanned"}
                        $datastores = $Esx|Get-Datastore -ErrorAction Stop
                        ForEach ($ds in $datastores) {
                            $dsdisknaa = $ds.ExtensionData.Info.Vmfs.Extent.DiskName
                            if ($dsdisknaa -eq $volToResignature.Extent[0].Device.DiskName) {
                                $ResigDsName = $ds.Name
                            }
                        }
                        $ResigVol|Add-Member -Name VolName -MemberType NoteProperty -Value $ConnectedVol.Name
                        $ResigVol|Add-Member -Name EsxHost -MemberType NoteProperty -Value $Esx
                        $ResigVol|Add-Member -Name DsName -MemberType NoteProperty -Value $ResigDsName
                        $ResigVols += $ResigVol
                    }

                    else {
                        OutputLogData -category "INFO" -message "User chose to skip resig operation for resolvable unresolved VMFS volume on Connected Pure Volume [$($ConnectedVol.Name)]."
                        continue # continue on with next iteration of innermost loop, which is ForEach of $Pg.ConnectedPgVolumes
                    }
                }
            }
        }
    }
}

if ($ResigVols.Count -eq 0) {
    OutputLogData -category "INFO" -message "No Volumes Resignatured - so exiting..."

    OutputLogData -category "INFO" -message "Disconnecting from vCenter $($CustomerConfig.TargetVcenterFqdn)..."
    Disconnect-VIServer -Server $($CustomerConfig.TargetVcenterFqdn) -Confirm:$False

    ForEach ($ArrayRest in $VerifiedPgs.PgPureFlashArrayRest) {
        OutputLogData -category "INFO" -message "Disconnecting from $($ArrayRest.ArrayName)..."
        Disconnect-Pfa2Array -Array $ArrayRest
        if ($?) {OutputLogData -category "INFO" -message "...Disconnected Successfully."}
    }
    exit
}

OutputLogData -category "INFO" -message "Resignatured Volumes Details:"
$ResigVols|Format-List

# Moved or copied ?  Ref: https://knowledge.broadcom.com/external/article/320246/changing-or-keeping-a-uuid-for-a-moved-v.html
OutputLogData -category "INFO" -message $myvarDivider
OutputLogData -category "INFO" -message "------------- Register discovered Virtual Machines -------------------"
OutputLogData -category "INFO" -message $myvarDivider
OutputLogData -category "INFO" -message "You will next have the option of registering any discovered Virtual Machines.
                           One fundamental question must be answered first. This script will not perform the initial startup
                           of any newly registered VMs; however, it is important to understand that when the initial startup
                           of them occurs, vCenter will realize these VMs were at one point in a different location and the user
                           powering on each VM would have to respond to the question regarding whether the VM was MOVED or COPIED.
                           That is not scalable if recovering 40+ VMs, so you'll have the option to inject the extra option [uuid.action]
                           into each VM's VMX file just after registration.  Below, you'll be asked to provide the desired response.

                           Typing [moved] will suppress the pending automatic calculation of a new [bios.uuid] value for all the
                           VMs being registered.
                       
                           Typing [copied] will allow a new [bios.uuid] to be calculated and set for all the
                           VMs being registered.

                           Typing [skip] will skip this step and anyone powering on the newly registered VMs will have to respond
                           manually.
                       
                           Suggestions:
                       
                             1. If this is a real DR event, always specify [moved].  This choice reflects reality.
                             2. If this is a simulated DR event, due to our simulation method, also specify [moved].
                             3. If by chance a recovery is in the same vCenter (highly unusual), specify [copied].
                       
                           Keep in mind we are almost always registering these recovered VMs in a different vCenter, so even if
                           the original VM is left registered in the original vCenter, there won't be any [bios.uuid] conflict so
                           choosing [moved] is safe, and has the benefit of being more likely to allow the MAC address to remain
                           the same in the new location, be it very short term or longer term.`n"

$myAnswer = Read-Host "Type the appropriate response - [moved] or [copied] or [skip]"
if ($myAnswer -in ("moved", "Moved", "MOVED")) {
    $uuidAction = "keep"
    Write-Output "`nRecovered VMs to be treated as if they were MOVED."
}
elseif ($myAnswer -in ("copied", "Copied", "COPIED")) {
    $uuidAction = "create"
    Write-Output "`nRecovered VMs to be treated as if they were COPIED."
}
else {
    Write-Output "`nNo [uuid.action] will be set so the MOVED or COPIED prompt will arise on startup of each VM."
}

if ($uuidAction) {
    $newVmSpec = New-Object VMware.Vim.VirtualMachineConfigSpec
    $newVmOptionsSpec = New-Object VMware.Vim.OptionValue
    $newVmOptionsSpec.key = "uuid.action"
    $newVmOptionsSpec.value = $uuidAction
    $newVmSpec.extraConfig += $newVmOptionsSpec
}

# Each $ResigVol is a PS Custom Object.  The EsxHost property is an object itself, given
# it is the host returned by Get-VMHost. The properties of the $ResigVol object are the bare
# minimum required to be able to loop through each, find all .vmx Virtual Machine files
# within their folders, and register them with the EsxHost.

ForEach ($ResigVolObj in $ResigVols) {
    $dsView = Get-View -ViewType Datastore -filter @{"Name"="$($ResigVolObj.DsName)"}
    $dsBrowserView = Get-View $dsView.Browser
    $SearchSpec = New-Object VMware.Vim.HostDatastoreBrowserSearchSpec
    $SearchSpec.MatchPattern = "*.vmx"
    $DatastorePath = "[" + $dsView.Summary.Name + "]"
    $SearchResult = $dsBrowserView.SearchDatastoreSubFolders($DatastorePath, $SearchSpec)|Where-Object {$_.FolderPath -notmatch ".snapshot"}|ForEach-Object {$_.FolderPath + ($_.File|Select-Object Path).Path}
    OutputLogData -category "INFO" -message "Datastore Browser Search found these Virtal Machines to Register:"
    ForEach ($vmxFilePath in $SearchResult) {
        Write-Host $vmxFilePath
    }
    
    
    # Note the "`n" embedded in Read-Host string, which just forces a newline for readability.
    $myAnswer = Read-Host "`nPress [Y] to continue with registration, or [N] to browse the next Datastore "
    if ($myAnswer -in ("Y", "y")) {
        $existingVmObjs = @()
        $newVmObjs = @()
        ForEach ($vmxFilePath in $SearchResult) {
            $vmName = [System.IO.Path]::GetFileNameWithoutExtension("$vmxFilePath")
            # The try/catch use is required here, Get-VM returns a non-terminating error by default if no VM
            # object is found.  We set a default ErrorAction of "Stop" for safety at the top of this entire
            # script, so we have to catch this error, and we expect to get this error so this just looks a bit
            # janky.
            try {
                $existingVmObj = Get-VM -Name "$vmName"
                OutputLogData -category "WARN" -message "Skipping VM [$vmName] as it appears to be already registered."
                $existingVmObjs += $existingVmObj
            }
            catch [VMware.VimAutomation.Sdk.Types.V1.ErrorHandling.VimException.VimException] {
                OutputLogData -category "INFO" -message "Registering VM named [$vmName] with ESX Host [$($ResigVolObj.EsxHost.Name)]..."
                $folderObj = Get-Folder -Name "Discovered virtual machine"
                # Note that -VMFilePath param expects a string, -VMHost expects an object, -Location expects an object.
                $newVmObj = New-VM -VMFilePath "$vmxFilePath" -VMHost $ResigVolObj.EsxHost -Location $folderObj
                # Here the extra option and value of uuid.action = "keep" or "create" is set in the VM config (VMX) if applicable.
                if ($newVmSpec) {
                    $newVmObj.Extensiondata.ReconfigVM_Task($newVmSpec)
                }
                $newVmObjs += $newVmObj
            }
            catch {
                OutputLogData -category "ERROR" -message "An unhandled exception occurred:"
                OutputLogData -category "ERROR" -message "$($Error[0].Exception)"
            }
        }
        if ($existingVmObjs.Count -ne 0) {
            OutputLogData -category "INFO" -message "Already registered Virtual Machines:"
            $existingVmObjs|ForEach-Object {write-host $_.Name}
        }
        if ($newVmObjs.Count -ne 0) {
            OutputLogData -category "INFO" -message "Newly registered Virtual Machines:"
            $newVmObjs|ForEach-Object {write-host $_.Name}
        }
    }
    else {
        OutputLogData -category "INFO" -message "User chose to skip Registration of the discovered Virtual Machines."
    }
}

Write-Host ""
OutputLogData -category "INFO" -message "Disconnecting from vCenter $($CustomerConfig.TargetVcenterFqdn)..."
Disconnect-VIServer -Server $($CustomerConfig.TargetVcenterFqdn) -Confirm:$False

ForEach ($ArrayRest in $VerifiedPgs.PgPureFlashArrayRest) {
    OutputLogData -category "INFO" -message "Disconnecting from $($ArrayRest.ArrayName)..."
    Disconnect-Pfa2Array -Array $ArrayRest
    if ($?) {OutputLogData -category "INFO" -message "...Disconnected Successfully."}
}