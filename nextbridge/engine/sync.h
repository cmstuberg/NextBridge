/* NextBridge's two-way folder sync (board e56, slice 2): one local folder <-> one folder in the
 * Nextcloud files, through libppcdav. Plain C (CoreFoundation only for Unicode), 10.4+.
 *
 * Each run:
 *   1. remote: the folder's tree, skipping any subfolder whose etag is the one recorded when the
 *      two sides last agreed (Nextcloud changes a folder's etag when anything below it changes)
 *   2. local: the whole tree (getdirentriesattr on HFS+: ~0.7 s for 10,000 files on a G3)
 *   3. renames: a new local path with the inode of a vanished one, or a new remote path with the
 *      fileid of a vanished one, becomes a MOVE / rename instead of delete + copy
 *   4. a three-way compare of local, remote and the recorded base per path:
 *        one side changed            copy it over (uploads replace only the version we saw)
 *        both changed, same bytes    nothing to do
 *        both changed, different     the server's copy keeps the name; the local one becomes
 *                                    "name (conflicted copy, <Mac> <date time>).ext" and goes up too
 *        edited here, deleted there  the edit wins (and the other way round)
 *        deleted, unchanged there    deleted there too: local deletes go to the Trash, remote ones to
 *                                    Nextcloud's trash
 *   5. no download that would leave less than the free-space reserve on the disk (512 MB by
 *      default): those files wait, counted in no_space
 *   6. too many deletes at once (more than 20 files and more than a quarter of them; on-demand: more
 *      than 20): the deletes wait and NB_EDELETES comes back (everything else is synced), until
 *      the caller allows them.
 *
 * Crash safety: what both sides agreed on is appended to a journal after every step and folded into
 * a snapshot at the end of a run. A run stopped anywhere loses nothing: the next run sees the
 * same file on both sides and adopts it (same bytes), or finishes the step.
 * Downloads land in <local>/.nextbridge-tmp first and are moved into place only when complete.
 * Mac names are NFD; the server's are NFC: paths are compared NFC. */
#ifndef NB_SYNC_H
#define NB_SYNC_H

#include "ppcdav.h"

enum { NB_EDELETES = 100,       /* paused: too many deletes (see pending_deletes) */
       NB_EGONE = 101 };        /* the remote folder vanished: nothing done */

typedef struct nb_sync_opts {
  const char *local_root;       /* absolute */
  const char *remote_root;      /* in the files, "" = all of them */
  const char *state_dir;        /* this pair's state (created) */
  const char *trash_dir;        /* local deletes go here; NULL = ~/.Trash */
  const char *mac_name;         /* for conflicted copies; NULL = this Mac's name */
  int allow_deletes;            /* go ahead even with many deletes */
  int restore_deletes;          /* instead of deleting, put back: what's gone on one side comes back
                                   from the other (the answer "no" to the delete prompt) */
  int on_demand;                /* the Finder mirror: files from Nextcloud arrive as placeholders (0 bytes,
                                   type NBph creator NBrg); nb_ondemand downloads or frees them; a
                                   downloaded file syncs two-way; more than 20 deletes always wait */
  const char *const *exclude;   /* paths (relative to remote_root) left out entirely; NULL-terminated */
  int send_only;                /* "send to Nextcloud only": the Mac's new and changed files go up;
                                   deleting on the Mac frees space here and leaves Nextcloud's copy;
                                   nothing comes down; a Mac file deleted in Nextcloud goes up again;
                                   both changed: Nextcloud's copy is kept as a conflicted copy there */
  long long reserve;            /* bytes to leave free on the local disk; 0 = 512 MB, -1 = none */
  /* what happened, as it happens: "begin" (before the first step of a run that has any), then
   * "up", "down", "delete-here", "delete-there", "move-here", "move-there", "conflict", "skip" */
  void (*event)(void *ctx, const char *kind, const char *path);
  void *eventctx;
  int settle;                   /* don't upload files changed in the last N seconds (default use 2) */
  /* fault injection (tests): called before (after=0) and after (after=1) every step; nonzero
   * stops the run there, as a crash would (after=1: the step is done but not recorded) */
  int (*fault)(void *ctx, int after);
  void *faultctx;
  void (*log)(void *ctx, const char *line);
  void *logctx;
} nb_sync_opts;

typedef struct nb_sync_result {
  int uploaded, downloaded, deleted_local, deleted_remote, moved_local, moved_remote;
  int folders, conflicts, adopted, skipped, errors, deferred, no_space, placeholders;
  int pending_deletes, files;   /* NB_EDELETES: how many; files known after the run */
  int steps;                    /* everything done (0 = in sync) */
} nb_sync_result;

int nb_sync(dav_session *s, const nb_sync_opts *o, nb_sync_result *r, dav_err *err);

/* On-demand files (o->on_demand pairs): download the placeholder(s) at rel (a file, or everything
 * under a folder), or free them again (back to placeholders; a file changed here since its last
 * sync is left alone and counted in r->deferred). Run where nb_sync for the same pair isn't. */
enum { NB_HYDRATE = 1, NB_FREE = 2 };
int nb_ondemand(dav_session *s, const nb_sync_opts *o, const char *rel, int action, nb_sync_result *r, dav_err *err);
int nb_is_placeholder(const char *path);                /* a 0-byte file typed NBph / NBrg */
int nb_make_placeholder(const char *path, long mtime);  /* (also for tests) */

/* helpers shared with the tests */
char *nb_nfc(const char *utf8);                       /* malloc'd */
int   nb_ignored(const char *name);                   /* .DS_Store, ._*, our temp folder, ... */

#endif
