#include "ProtocolBridge.h"
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

// Emit exactly the bytes accepted by the same parser used on the phone.
// No endpoint is dialed and no installation or Keychain is opened.
int main(int argc, char **argv) {
    if (argc != 2) {
        return 2;
    }
    int fd = open(argv[1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        return 2;
    }
    struct stat meta;
    if (fstat(fd, &meta) != 0 || !S_ISREG(meta.st_mode) ||
        (meta.st_mode & (S_IWGRP | S_IWOTH)) != 0 || meta.st_size <= 0 || meta.st_size > 16384) {
        close(fd);
        return 2;
    }
    FILE *input = fdopen(fd, "rb");
    if (input == NULL) {
        close(fd);
        return 2;
    }
    uint8_t bytes[16385];
    size_t n = fread(bytes, 1, sizeof bytes, input);
    int read_ok = !ferror(input) && feof(input) && n == (size_t)meta.st_size;
    fclose(input);
    if (!read_ok) {
        return 2;
    }
    XMNativeSession *parsed = xm_session_new(bytes, n);
    if (parsed == NULL) {
        return 2;
    }
    xm_session_free(parsed);
    return fwrite(bytes, 1, n, stdout) == n && fflush(stdout) == 0 ? 0 : 2;
}
