/* Host libarchive probe: real gzip/pax round-trip, never an iPhone test. */
#include <archive.h>
#include <archive_entry.h>
#include <assert.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv) {
    assert(argc == 2);
    assert(archive_version_number() == 3008011);
    const char payload[] = "minis-ci-gzip-tar\n";
    struct archive *a = archive_write_new();
    assert(a);
    assert(archive_write_add_filter_gzip(a) == ARCHIVE_OK);
    assert(archive_write_set_format_pax_restricted(a) == ARCHIVE_OK);
    assert(archive_write_open_filename(a, argv[1]) == ARCHIVE_OK);
    struct archive_entry *entry = archive_entry_new();
    assert(entry);
    archive_entry_set_pathname(entry, "etc/probe");
    archive_entry_set_filetype(entry, AE_IFREG);
    archive_entry_set_perm(entry, 0644);
    archive_entry_set_size(entry, sizeof(payload) - 1);
    archive_entry_set_uid(entry, 42);
    archive_entry_set_gid(entry, 43);
    assert(archive_write_header(a, entry) == ARCHIVE_OK);
    assert(archive_write_data(a, payload, sizeof(payload)-1) == (la_ssize_t)(sizeof(payload)-1));
    archive_entry_clear(entry);
    archive_entry_set_pathname(entry, "probe-link");
    archive_entry_set_filetype(entry, AE_IFLNK);
    archive_entry_set_perm(entry, 0777);
    archive_entry_set_symlink(entry, "etc/probe");
    archive_entry_set_size(entry, 0);
    assert(archive_write_header(a, entry) == ARCHIVE_OK);
    archive_entry_free(entry);
    assert(archive_write_close(a) == ARCHIVE_OK);
    assert(archive_write_free(a) == ARCHIVE_OK);
    FILE *fp = fopen(argv[1], "rb");
    assert(fp && fgetc(fp) == 0x1f && fgetc(fp) == 0x8b);
    assert(fclose(fp) == 0);
    a = archive_read_new();
    assert(a);
    assert(archive_read_support_filter_gzip(a) == ARCHIVE_OK);
    assert(archive_read_support_format_tar(a) == ARCHIVE_OK);
    assert(archive_read_open_filename(a, argv[1], 65536) == ARCHIVE_OK);
    assert(archive_read_next_header(a, &entry) == ARCHIVE_OK);
    assert(archive_filter_code(a, 0) == ARCHIVE_FILTER_GZIP);
    assert(strcmp(archive_entry_pathname(entry), "etc/probe") == 0);
    assert(archive_entry_filetype(entry) == AE_IFREG);
    assert(archive_entry_uid(entry) == 42 && archive_entry_gid(entry) == 43);
    char buffer[64] = {0};
    assert(archive_read_data(a, buffer, sizeof(buffer)) == (la_ssize_t)(sizeof(payload)-1));
    assert(memcmp(buffer, payload, sizeof(payload)-1) == 0);
    assert(archive_read_next_header(a, &entry) == ARCHIVE_OK);
    assert(archive_entry_filetype(entry) == AE_IFLNK);
    assert(strcmp(archive_entry_symlink(entry), "etc/probe") == 0);
    assert(archive_read_next_header(a, &entry) == ARCHIVE_EOF);
    assert(archive_read_free(a) == ARCHIVE_OK);
    puts("PASS: host libarchive 3.8.11 gzip/tar round-trip, file metadata and symlink");
    return 0;
}
