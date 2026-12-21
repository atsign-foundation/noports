---
title: full-install-overview
---

# Overview of the Process

Before you begin, you may want an overview of the guide.

<details>

<summary>&#x3C;- Click the arrow to open the overview</summary>

**Step 1**: Client machine setup

* This process will involve installing the client and activation software on the client machine (1.1 & 1.2)
* Then we will activate the management keys on your client machine (1.3 & 1.4)
  * The management keys allow you to administer more keys for other devices and should be kept in a safe place

**Step 2**: Device setup

* This process looks similar to step one, but will be done on the device
* This step will install the device and activation installer on the device (2.1 & 2.2)

**Step 3**: Activating the device

* Since we created the management keys on the client, we will now authorize a set of keys for the device.
* These new keys for the device will be cut on the device. Every device you enrol on an Atsign as these guides describe can read and write that Atsign's NoPorts records, including the records the other devices on it use. Treat the Atsign as the trust boundary: put devices on one Atsign only when they trust each other, and give each device an Atsign of its own when they must not.
* First we will generate an authorized pass code from the client (3.1)
* We will use that passcode to generate an authorization request on the device (3.2)
* Then we will approve the authorization request from the device (3.3)

</details>
