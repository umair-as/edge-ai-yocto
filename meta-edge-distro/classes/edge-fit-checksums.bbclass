# On a cold build kernel-signing-keys-native creates the pair after task
# signatures are computed. Track existing files so key rotation invalidates users.
def edge_fit_checksum(d, suffix):
    path = os.path.join(d.getVar("UBOOT_SIGN_KEYDIR"), d.getVar("UBOOT_SIGN_KEYNAME") + suffix)
    required = d.getVar("FIT_GENERATE_KEYS") != "1" or os.path.exists(path)
    return "%s:%s" % (path, required)
