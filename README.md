## Introduction

This Project was developed to enable a consistent method for the following workflow:  

1. Recover Pure Flash Array Protection Groups at a target Pure Flash Array.
2. Connect, resignature, and mount datastore volumes recovered from latest snapshot.
3. Search for and register any VMs found in the datastore(s).

Hosting customers are offered DR as an additional service.  The typical DR customer will have dedicated VMware datastores, backed by Pure Storage volumes that are members of a Pure Protection Group with a periodic snapshot/replication schedule for replication to the target Flash Array.  A configuration file in json format describes a given customer configuration and serves as input to the PureRecovery.ps1 script.  The script will perform the following steps:

1. Display the customer configuration read from the input file.
2. Connect to the target Flash Array and display the most recent snapshot(s) available for recovery.
3. Recover each protection group at the target site.
4. Connect recovered volumes to the correct Pure Host Group representing a VMware HA cluster.
5. Connect to the target vCenter - and for each connected volume:
    - Select an appropriate ESXi host to carry out operations.
    - Rescan HBAs if necessary to positively ID the newly connected volume.
    - Resignature the volume and mount as a datastore for all cluster hosts.
    - Browse the datastore and register all VMs found in the datastore.


## Requirements

The script is designed to be executed from either a Windows workstation or server that has connectivity to the target Flash Array and target vCenter.  Powershell is required, along with the PowerCLI and the Pure Powershell SDK2 modules.  The user executing the script must be prepared to provide credentials for a user with admin rights in the target Flash Array and vCenter.  Specifics:

- Powershell 5.1.19041.2364 (tested/developed on this version)
- Pure Storage Powershell SDK2 2.16.12.0 (tested/developed on this version)
- VMware.PowerCLI 13.0.0 build 20829139 (tested/developed one this version)
- The Pure Storage SDK2 requires these minimum PowerShell Versions:
  - Windows 10,11 - 5.1.17134.858
  - Windows Server 2022 - 5.1.20438.320
  - Windows Server 2019 - 5.1.17763.1007
  - Windows Server 2016 - 5.1.14393.3471


## Notes, Limitations, etc.

The "unit of work" here is one customer.  A config file describes the setup for one customer.  Depending in part on how many virtual machines they have to protect etc..., a given customer's virtual machines may be spread across more than one Datastore (and hence Pure volume).  Each customer will typically have one Pure Protection Group defined, with one or more Volumes protected.  Snapshot/replication scheduling/retention is on a per-Protection Group basis.  In some cases, a single customer may need alternate snapshot/replication scheduling, and in this case more than one Protection Group may be required.  In some cases, a customer may have virtual machines that are spread across Datastores whose backing Pure Volumes are each presented from different Pure Flash Arrays.  This scenario would also require multiple Protection Groups.

The PureRecovery.ps1 script depends on an accurate and properly formatted configuration file describing a protected customer.  Below is a sample file describing a fictitious customer "Pgtest":

```json
{    
    "Customer":"Pgtest",
    "SourceVcenterFqdn":"site1-vcenter.test.net",
    "TargetVcenterFqdn":"site2-vcenter.test.net",
    "ProtectionGroups": [
        {
            "PgName":"SITE1PURE02-SITE2PURE02-PG00-PGTEST",
            "SourceFaName":"site1-pure02",
            "SourceFaFqdn":"site1-pure02.test.net",
            "TargetFaName":"site2-pure02",
            "TargetFaFqdn":"site2-pure02.test.net",
            "PgVolumes": [
                {
                    "VolName": "SITE1HOSVMHPRD-DRSTOR00-PGTEST",
                    "PureHostGroup":"SITE2CRPVMHPRD-Cluster",
                    "VcenterHaClus":"SITE2_HA_CLUSTER"
                },
                {
                    "VolName": "SITE1HOSVMHPRD-DRSTOR01-PGTEST",
                    "PureHostGroup":"SITE2CRPVMHPRD-Cluster",
                    "VcenterHaClus":"SITE2_HA_CLUSTER"
                }
            ]
        },
        {
            "PgName":"SITE1PURE04-SITE2PURE02-PG00-PGTEST",
            "SourceFaName":"site1-pure04",
            "SourceFaFqdn":"site1-pure04.test.net",
            "TargetFaName":"site2-pure02",
            "TargetFaFqdn":"site2-pure02.test.net",
            "PgVolumes": [
                {
                    "VolName":"SITE1CRPVMHPRD-DRSTOR00-PGTEST",
                    "PureHostGroup":"SITE2CRPVMHPRD-Cluster",
                    "VcenterHaClus":"SITE2_HA_CLUSTER"
                }
            ]
        }
    ]
}
```

  In the example configuration definition above, "Site1" is the source site and "Site2" is the target (DR) site.  Virtual Machines are spread across 3 Pure Volumes, and those Volumes are presented from 2 different Pure Flash Arrays in Site1.  A Protection Group in each Pure Flash Array is replicated to a single target Pure Flash Array at the target Site.  Keys and Values reference listed below:

- Customer - Customer Name, for reference only.
- SourceVcenterFqdn
  - The fully qualified domain name of the source vCenter.
  - For reference only at this time.
- TargetVcenterFqdn
  - The fully qualified domain name of the target vCenter.
  - Used as the value for the -Server parameter of the Connect-VIServer cmdlet.
- ProtectionGroups
  - PgName
    - The name of the Pure Protection Group in the source Pure Flash Array.
    - Case sensitive ! (due to use with PureCLI)
  - SourceFaName
    - The name of the source Pure Flash Array.
    - Use what is seen in the UI at Settings = = > System.
    - For reference only at this time.
  - SourceFaFqdn
    - The fully qualified domain name of the source Pure Flash Array.
    - For reference only at this time.
  - TargetFaName
    - The name of the target Pure Flash Array.
    - Use what is seen in the UI at Settings = = > System.
    - For reference only at this time.
  - TargetFaFqdn
    - The fully qualified domain name of the target Pure Flash Array.
    - Used as the value for the -Endpoint parameter of the Connect-Pfa2Array cmdlet.
  - PgVolumes
    - VolName
      - The name of a Pure Volume that is a member of this Protection Group.
      - Used in multiple operations.
    - PureHostGroup
      - The name of the Pure Host Group at the **target** Pure Flash Array.
      - The volume will be connected to this Pure Host Group at the target.
      - The members of this Pure Host Group should be members of the corresponding VcenterHaClus specified below.
    - VcenterHaClus
      - The name of the vSphere HA Cluster at the **target** vCenter.
      - Any virtual machines in the volume will be registered using a connected host in this vSphere HA Cluster.