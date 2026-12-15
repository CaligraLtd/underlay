// Build for arm64 Linux and pass the binary to tests/platform.py --kvm-probe.
// Creating a VM tests more than the presence of the guest device node.
#include <fcntl.h>
#include <linux/kvm.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <unistd.h>

int main(void)
{
    int kvm = open("/dev/kvm", O_RDWR);
    if (kvm < 0) {
        perror("/dev/kvm");
        return 1;
    }
    if (ioctl(kvm, KVM_GET_API_VERSION, 0) != KVM_API_VERSION) {
        fprintf(stderr, "Unexpected KVM API version\n");
        return 1;
    }
    int vm = ioctl(kvm, KVM_CREATE_VM, KVM_VM_TYPE_ARM_IPA_SIZE(36));
    if (vm < 0) {
        perror("KVM_CREATE_VM");
        return 1;
    }
    close(vm);
    close(kvm);
    puts("KVM_CREATE_VM passed");
    return 0;
}
