// Provisions the Microsoft Entra app people sign in to DeltaForge with, so the
// deployment's single sign-on is managed as code instead of by hand. It creates
// its directory objects through the Microsoft Graph Bicep extension:
//
//   application         a web registration whose redirect URI is the control
//                       plane's callback, carrying one app role, DeltaForge.User,
//                       that gates who may sign in. Single-tenant by default;
//                       multi-tenant when a second organization also needs to
//                       sign in (see signInAudience below).
//   federated           when a managed identity is named, the registration trusts
//   credential          it in place of a client secret: the control plane proves
//                       itself with a token of that identity, so there is no
//                       secret to store, leak or rotate.
//   servicePrincipal    the enterprise application, with
//                       appRoleAssignmentRequired set: Entra then refuses to
//                       issue a token to anyone who is not assigned the app role,
//                       so "any tenant user" becomes "only assigned members".
//   appRoleAssignedTo   an assignment of the DeltaForge.User role to one security
//                       group in THIS app's home tenant, when its object id is
//                       given. Every member of that group (and only them) can
//                       sign in.
//
// The role value must never change on a live registration: changing it would
// revoke every existing assignment.
//
// The deploying principal needs Microsoft Graph's Application.ReadWrite.OwnedBy
// (or a directory role that writes applications, such as Application
// Administrator): it is made an owner of the registration and of its service
// principal, which that permission requires before it may create or change them.
// Assigning a GROUP to the role needs Microsoft Entra ID P1. The extension is
// enabled in bicepconfig.json in this directory.
//
// With assignment required and no group id, NO ONE can sign in until members are
// assigned (here on the next deploy, or by hand in the enterprise application).
// That is the secure-by-default posture: access is denied until a group is named,
// never open to the whole tenant.
//
// When signInAudience is multi-tenant, appRoleAssignmentRequired still applies,
// but this template cannot grant role assignments in a FOREIGN tenant (the
// deploying principal has no directory write there). Each additional tenant's own
// admin must: (1) consent to the app once (which creates their own local
// enterprise application object), then (2) assign the DeltaForge.User role to
// their own users or groups on that local object, entirely within their own
// tenant.
//
// This file also deploys on its own, for a DeltaForge that runs somewhere other
// than Azure Container Apps:
//
//   az deployment group create -g <resource group> -f entra-app.bicep \
//     -p redirectUri=https://<host>/api/v1/auth/sso/callback
//
// A registration made that way without a managed identity needs a client secret,
// which Bicep cannot read back: add one with `az ad app credential reset` and give
// it to the platform as DELTA_FORGE_SSO_ENTRA_CLIENT_SECRET. The Terraform mirror
// in deploy/entra-app creates the secret itself.

extension microsoftGraphV1

@description('Display name of the app registration as it appears in Entra and on the consent prompt.')
param displayName string = 'DeltaForge'

@description('Stable unique name for the registration (the Graph identity key used to find and update it across deploys). Lowercase, no spaces. Two deployments in one tenant need two names.')
param uniqueName string = 'deltaforge'

@description('The exact address Entra returns the browser to: the deployment\'s public URL followed by /api/v1/auth/sso/callback.')
param redirectUri string

@description('Object (principal) id of the user-assigned managed identity the control plane runs with, which the registration then trusts in place of a client secret. Empty leaves the registration to authenticate with a secret.')
param managedIdentityPrincipalId string = ''

@description('Object id of the Entra security group whose members may sign in. Its members are assigned the DeltaForge.User role. Empty leaves the app with assignment required but no members, so assign a group or users in the enterprise application before anyone can sign in. Only reaches users in THIS app\'s home tenant; a foreign tenant assigns its own users itself once it has consented.')
param allowedGroupObjectId string = ''

@description('AzureADMyOrg (default) restricts sign-in to this app\'s home tenant. AzureADMultipleOrgs additionally allows any tenant that has consented to the app; the control plane\'s own allowed-tenant list is the actual gate on which of those tenants are trusted.')
@allowed(['AzureADMyOrg', 'AzureADMultipleOrgs'])
param signInAudience string = 'AzureADMyOrg'

// A deterministic id for the app role, stable across deploys so re-running the
// template updates the same role rather than churning a new one. Roles are keyed
// by id inside the application, so this must not change once members are assigned
// against it.
var appRoleId = guid(uniqueName, 'DeltaForge.User')

// Microsoft Graph's well-known app id, and the id of its User.Read delegated
// permission: the baseline consent a sign-in app needs so the account can read its
// own profile.
var microsoftGraphAppId = '00000003-0000-0000-c000-000000000000'
var userReadScopeId = 'e1fe6dd8-ba31-4d61-89e7-88639da4683d'

resource application 'Microsoft.Graph/applications@v1.0' = {
  uniqueName: uniqueName
  displayName: displayName
  signInAudience: signInAudience
  // The deploying principal owns the registration, so a permission limited to
  // owned applications can manage it.
  owners: {
    relationships: [
      deployer().objectId
    ]
  }
  // The control plane redeems the code itself, so this is a confidential web
  // client. Tokens are never issued to the browser.
  web: {
    redirectUris: [
      redirectUri
    ]
    implicitGrantSettings: {
      enableAccessTokenIssuance: false
      enableIdTokenIssuance: false
    }
  }
  // Only the groups assigned to this application reach the token, so a rule may
  // map one onto a DeltaForge role and a person in hundreds of groups still fits.
  groupMembershipClaims: 'ApplicationGroup'
  optionalClaims: {
    idToken: [
      {
        name: 'email'
        essential: false
      }
      {
        name: 'upn'
        essential: false
      }
    ]
  }
  appRoles: [
    {
      id: appRoleId
      allowedMemberTypes: [
        'User'
      ]
      displayName: 'DeltaForge User'
      description: 'May sign in to DeltaForge. Assignment is required, so only members of this role reach the app.'
      value: 'DeltaForge.User'
      isEnabled: true
    }
  ]
  requiredResourceAccess: [
    {
      resourceAppId: microsoftGraphAppId
      resourceAccess: [
        {
          id: userReadScopeId
          type: 'Scope'
        }
      ]
    }
  ]

  // The managed identity's own token stands in for a client secret. The issuer is
  // this tenant's, the subject is the identity, and the audience is the one Entra
  // requires of every federated credential.
  resource platformCredential 'federatedIdentityCredentials@v1.0' = if (!empty(managedIdentityPrincipalId)) {
    name: '${application.uniqueName}/deltaforge-platform'
    description: 'The managed identity the DeltaForge control plane runs with.'
    issuer: '${environment().authentication.loginEndpoint}${tenant().tenantId}/v2.0'
    subject: managedIdentityPrincipalId
    audiences: [
      'api://AzureADTokenExchange'
    ]
  }
}

resource servicePrincipal 'Microsoft.Graph/servicePrincipals@v1.0' = {
  appId: application.appId
  owners: {
    relationships: [
      deployer().objectId
    ]
  }
  // The gate: Entra issues a token only to users assigned an app role on this
  // enterprise application.
  appRoleAssignmentRequired: true
}

// Assign the whole group to the DeltaForge.User role in one grant. Entra expands
// group membership at sign-in, so adding or removing a person from the group
// changes their access with no redeploy.
resource groupAssignment 'Microsoft.Graph/appRoleAssignedTo@v1.0' = if (!empty(allowedGroupObjectId)) {
  appRoleId: appRoleId
  principalId: allowedGroupObjectId
  resourceId: servicePrincipal.id
}

@description('Client (application) id of the registration: DELTA_FORGE_SSO_ENTRA_CLIENT_ID.')
output clientId string = application.appId

@description('Object id of the enterprise application (service principal), where members are assigned.')
output servicePrincipalObjectId string = servicePrincipal.id

@description('Value of the app role that gates sign-in; appears in the token roles claim for assigned users.')
output appRoleValue string = 'DeltaForge.User'
