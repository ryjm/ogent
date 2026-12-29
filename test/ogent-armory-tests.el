;;; ogent-armory-tests.el --- Tests for Org-native armories -*- lexical-binding: t; -*-

;;; Commentary:
;; Tests for the Org-backed armory storage scaffold.

;;; Code:

(require 'cl-lib)
(require 'ogent-test-helper)
(require 'ogent-armory)
(require 'ogent-armory-conversations)
(require 'org)

(defmacro ogent-armory-test-with-temp-dir (var &rest body)
  "Bind VAR to a retained temporary directory while running BODY."
  (declare (indent 1) (debug t))
  `(let ((,var (directory-file-name
                (ogent-test--provision-store-directory 'armory))))
     ,@body))

(defun ogent-armory-test--slurp (file)
  "Return FILE contents as a string."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defconst ogent-armory-test--issues-jsonl-epic
  (concat
   "{\"id\":\"ogent-100\",\"title\":\"Epic\",\"status\":\"open\","
   "\"priority\":1,\"issue_type\":\"epic\","
   "\"created_at\":\"2026-07-01T00:00:00Z\",\"created_by\":\"jake\","
   "\"updated_at\":\"2026-07-01T00:00:00Z\",\"source_repo\":\"ogent\","
   "\"compaction_level\":0,\"original_size\":0}")
  "A parent bead line shaped exactly like a br `.beads/issues.jsonl' export.")

(defconst ogent-armory-test--issues-jsonl-child
  (concat
   "{\"id\":\"ogent-101\",\"title\":\"Child\",\"status\":\"open\","
   "\"priority\":2,\"issue_type\":\"task\","
   "\"created_at\":\"2026-07-01T00:00:01Z\",\"created_by\":\"jake\","
   "\"updated_at\":\"2026-07-01T00:00:01Z\","
   "\"dependencies\":[{\"issue_id\":\"ogent-101\","
   "\"depends_on_id\":\"ogent-100\",\"type\":\"parent-child\","
   "\"created_at\":\"2026-07-01T00:00:02Z\",\"created_by\":\"jake\","
   "\"metadata\":\"{}\",\"thread_id\":\"\"}],"
   "\"source_repo\":\"ogent\",\"compaction_level\":0,\"original_size\":0}")
  "A child bead line carrying a parent-child dependency, br-export shaped.")

(defconst ogent-armory-test--issues-jsonl-pinned
  (concat
   "{\"id\":\"ogent-102\",\"title\":\"Pinned\",\"status\":\"open\","
   "\"priority\":2,\"issue_type\":\"task\","
   "\"created_at\":\"2026-07-01T00:00:03Z\",\"created_by\":\"jake\","
   "\"updated_at\":\"2026-07-01T00:00:03Z\","
   "\"dependencies\":[{\"issue_id\":\"ogent-102\","
   "\"depends_on_id\":\"ogent-999\",\"type\":\"parent-child\","
   "\"created_at\":\"2026-07-01T00:00:04Z\",\"created_by\":\"jake\","
   "\"metadata\":\"{}\",\"thread_id\":\"\"}],"
   "\"source_repo\":\"ogent\",\"compaction_level\":0,\"original_size\":0}")
  "A bead line whose export parent conflicts with an Org property.")

(defun ogent-armory-test--write-issues-jsonl (dir &rest lines)
  "Write LINES as DIR's `.beads/issues.jsonl' and return the file.
Uses `write-region' directly to mimic an external `br' flush, which
never runs the in-Emacs armory cache invalidation."
  (let ((file (expand-file-name ".beads/issues.jsonl" dir)))
    (make-directory (file-name-directory file) t)
    (write-region (concat (string-join lines "\n") "\n")
                  nil file nil 'silent)
    file))

(defun ogent-armory-test--write-issue-link (dir file-name properties)
  "Write an issue-link Org record FILE-NAME with PROPERTIES under DIR."
  (ogent-armory--write-file
   (expand-file-name file-name dir)
   (concat "#+title: Issue\n\n* Issue\n"
           (ogent-armory--format-properties properties)
           "\n")))

(defun ogent-armory-test--parent-edge-p (graph from to)
  "Return non-nil when GRAPH carries a parent edge FROM -> TO."
  (seq-find (lambda (edge)
              (and (equal (plist-get edge :from) from)
                   (equal (plist-get edge :to) to)
                   (eq (plist-get edge :kind) 'parent)))
            (plist-get graph :edges)))

(ert-deftest ogent-armory-scaffold-creates-org-layout ()
  "Scaffolding creates the armory layout using Org files."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold
     dir "Acme Research"
     :kind "root"
     :description "Research lab"
     :create-editor t)
    (should (file-exists-p (expand-file-name "index.org" dir)))
    (should (file-directory-p (expand-file-name ".agents" dir)))
    (should (file-directory-p (expand-file-name ".agents/.conversations" dir)))
    (should (file-directory-p (expand-file-name ".jobs" dir)))
    (should (file-directory-p (expand-file-name ".armory-state" dir)))
    (should (file-exists-p (expand-file-name ".agents/editor/persona.org" dir)))
    (should-not (file-exists-p (expand-file-name "index.md" dir)))
    (should-not (directory-files-recursively dir "\\.md\\'"))
    (let ((content (ogent-armory-test--slurp
                    (expand-file-name "index.org" dir))))
      (should (string-match-p "#\\+title: Acme Research" content))
      (should (string-match-p ":OGENT_ARMORY: t" content))
      (should (string-match-p ":OGENT_KIND: root" content))
      (should (string-match-p ":OGENT_ARMORY_ID: acme-research-root" content)))))

(ert-deftest ogent-armory-find-root-discovers-parent-armory ()
  "Root discovery walks upward from nested directories."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Ops" :kind "root" :create-editor nil)
    (let ((nested (expand-file-name "work/research" dir)))
      (make-directory nested t)
      (let ((default-directory nested))
        (should (equal (file-truename dir)
                       (file-truename (ogent-armory-find-root))))))))

(ert-deftest ogent-armory-graph-build-ignores-user-org-hooks ()
  "Machine readers tolerate Org docs containing drawer-like examples."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Ops" :kind "root" :create-editor t)
    (make-directory (expand-file-name "specs" dir) t)
    (ogent-armory--write-file
     (expand-file-name "specs/parity.org" dir)
     (concat
      "#+title: Armory Parity\n\n"
      "* Notes\n"
      "#+begin_example\n"
      ":OGENT_AGENT_SCOPE: armory | global\n"
      ":OGENT_DISPLAY_NAME:\n"
      "#+end_example\n"))
    (let ((org-mode-hook (cons (lambda ()
                                 (org-cycle-hide-drawers 'all))
                               org-mode-hook)))
      (let ((graph (ogent-armory-build-graph dir)))
        (should (plist-get graph :nodes))
        (should (plist-get graph :edges))))))

(ert-deftest ogent-armory-agent-round-trips-org-persona ()
  "Agent personas are written and read as Org headings."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto"
             :name "CTO"
             :role "Architecture"
             :provider "codex-cli"
             :model "gpt-5.4"
             :permission-mode "default"
             :heartbeat "0 9 * * 1-5"
             :active t
             :workspace "engineering"
             :tags ("engineering" "strategy"))
     "Keep the technical plan brutally clear.")
    (let ((agent (ogent-armory-read-agent dir "cto")))
      (should (equal (plist-get agent :slug) "cto"))
      (should (equal (plist-get agent :name) "CTO"))
      (should (equal (plist-get agent :role) "Architecture"))
      (should (equal (plist-get agent :provider) "codex-cli"))
      (should (equal (plist-get agent :model) "gpt-5.4"))
      (should (equal (plist-get agent :permission-mode) "default"))
      (should (equal (plist-get agent :heartbeat) "0 9 * * 1-5"))
      (should (eq (plist-get agent :active) t))
      (should (equal (plist-get agent :workspace) "engineering"))
      (should (equal (plist-get agent :tags) '("engineering" "strategy")))
      (should (string-match-p "brutally clear" (plist-get agent :body))))
    (should (file-exists-p (expand-file-name ".agents/cto/persona.org" dir)))
    (should (file-directory-p (expand-file-name ".agents/cto/jobs" dir)))
    (should (file-directory-p (expand-file-name ".agents/cto/memory" dir)))))

(ert-deftest ogent-armory-agent-round-trips-armory-identity ()
  "Agent personas include Armory identity, dispatch, and skill fields."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto"
             :name "CTO"
             :display-name "Chief Architect"
             :icon "lambda"
             :color "#2255ff"
             :avatar "avatars/cto.png"
             :role "Architecture"
             :department "Engineering"
             :type "lead"
             :scope "armory"
             :can-dispatch t
             :provider "codex-cli"
             :adapter "codex-cli"
             :adapter-config "sandbox=workspace-write"
             :model "gpt-5.4"
             :effort "high"
             :runtime-mode "terminal"
             :budget "200000"
             :focus ("lisp" "specs")
             :goals ("ship parity" "keep Org durable")
             :channels ("org" "mail")
             :skills ("review" "planning")
             :recommended-skills ("security")
             :setup-complete t
             :last-heartbeat "2026-05-06T09:00:00-0700"
             :next-heartbeat "2026-05-07T09:00:00-0700"
             :active t
             :workspace "engineering"
             :tags ("engineering" "strategy"))
     "Keep the technical plan brutally clear.")
    (let ((agent (ogent-armory-read-agent dir "cto")))
      (should (equal (plist-get agent :display-name) "Chief Architect"))
      (should (equal (plist-get agent :icon) "lambda"))
      (should (equal (plist-get agent :department) "Engineering"))
      (should (equal (plist-get agent :type) "lead"))
      (should (equal (plist-get agent :scope) "armory"))
      (should (plist-get agent :can-dispatch))
      (should (equal (plist-get agent :adapter) "codex-cli"))
      (should (equal (plist-get agent :effort) "high"))
      (should (equal (plist-get agent :runtime-mode) "terminal"))
      (should (equal (plist-get agent :focus) '("lisp" "specs")))
      (should (equal (plist-get agent :skills) '("review" "planning")))
      (should (equal (plist-get agent :recommended-skills) '("security")))
      (should (plist-get agent :setup-complete)))))

(ert-deftest ogent-armory-agent-resolution-prefers-local-then-global ()
  "Agent resolution prefers armory-local personas before global personas."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-global-agent
     dir
     '(:slug "cto" :name "Global CTO" :department "Executive")
     "Global guidance.")
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "Local CTO" :department "Engineering")
     "Local guidance.")
    (let ((agent (ogent-armory-resolve-agent dir "cto")))
      (should (equal (plist-get agent :name) "Local CTO"))
      (should (eq (plist-get agent :scope) 'armory)))
    ;; Fallback: a sibling root seeded with only the global persona
    ;; resolves globally, without deleting the local persona above.
    (ogent-armory-test-with-temp-dir global-only
      (ogent-armory-scaffold
       global-only "Company" :kind "root" :create-editor nil)
      (ogent-armory-write-global-agent
       global-only
       '(:slug "cto" :name "Global CTO" :department "Executive")
       "Global guidance.")
      (let ((agent (ogent-armory-resolve-agent global-only "cto")))
        (should (equal (plist-get agent :name) "Global CTO"))
        (should (eq (plist-get agent :scope) 'global))))))

(ert-deftest ogent-armory-agent-resolution-uses-visible-unique-armories ()
  "Agent resolution can fall through to slug-unique visible child armories."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Root" :kind "root" :create-editor nil)
    (let ((child (expand-file-name "research" dir)))
      (ogent-armory-scaffold
       child "Research" :kind "child" :description "Lab" :create-editor nil)
      (ogent-armory-write-agent
       child
       '(:slug "analyst" :name "Analyst" :department "Research")
       "Analyze notes.")
      (let ((agent (ogent-armory-resolve-agent
                    dir "analyst" :include-visible t)))
        (should (equal (plist-get agent :name) "Analyst"))
        (should (eq (plist-get agent :scope) 'visible))
        (should (equal (file-truename child)
                       (file-truename (plist-get agent :source-root))))))))

(ert-deftest ogent-armory-agents-group-by-department-and-lead ()
  "Department projection groups agents and identifies dispatch-capable leads."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :department "Engineering" :type "lead"
             :can-dispatch t)
     "Lead engineering.")
    (ogent-armory-write-agent
     dir
     '(:slug "builder" :name "Builder" :department "Engineering"
             :type "specialist")
     "Build systems.")
    (ogent-armory-write-global-agent
     dir
     '(:slug "ops" :name "Ops" :department "Operations" :type "support")
     "Handle ops.")
    (let* ((groups (ogent-armory-agents-by-department dir))
           (engineering (seq-find
                         (lambda (group)
                           (equal (plist-get group :department)
                                  "Engineering"))
                         groups))
           (operations (seq-find
                        (lambda (group)
                          (equal (plist-get group :department)
                                 "Operations"))
                        groups)))
      (should engineering)
      (should operations)
      (should (equal (plist-get (plist-get engineering :lead) :slug) "cto"))
      (should (= 2 (length (plist-get engineering :agents))))
      (should (= 1 (length (plist-get operations :agents)))))))

(ert-deftest ogent-armory-job-round-trips-org-file ()
  "Agent jobs are written and read as Org task files."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "editor" :name "Editor" :role "Knowledge editor")
     "Maintain the knowledge base.")
    (ogent-armory-write-job
     dir "editor"
     '(:id "weekly-review"
           :name "Weekly Review"
           :cron "0 9 * * 1"
           :enabled t)
     "Review recent Org pages and file a summary.")
    (let ((job (ogent-armory-read-job dir "editor" "weekly-review")))
      (should (equal (plist-get job :id) "weekly-review"))
      (should (equal (plist-get job :agent) "editor"))
      (should (equal (plist-get job :name) "Weekly Review"))
      (should (equal (plist-get job :cron) "0 9 * * 1"))
      (should (eq (plist-get job :enabled) t))
      (should (string-match-p "recent Org pages" (plist-get job :body))))
    (should (file-exists-p
             (expand-file-name ".agents/editor/jobs/weekly-review.org" dir)))))

(ert-deftest ogent-armory-build-graph-connects-armory-agents-and-jobs ()
  "The armory graph connects armory, agent, and job records."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (ogent-armory-write-job
     dir "cto"
     '(:id "weekly-review" :name "Weekly Review" :cron "0 9 * * 1")
     "Review architecture notes.")
    (let* ((nested (expand-file-name "work/planning" dir))
           (_ (make-directory nested t))
           (graph (ogent-armory-build-graph nested))
           (nodes (plist-get graph :nodes))
           (edges (plist-get graph :edges)))
      (should (equal (plist-get graph :root) (file-truename dir)))
      (should (seq-find (lambda (node)
                          (equal (plist-get node :id) "armory:."))
                        nodes))
      (should (seq-find (lambda (node)
                          (equal (plist-get node :id) "agent:cto"))
                        nodes))
      (should (seq-find (lambda (node)
                          (equal (plist-get node :id) "job:cto/weekly-review"))
                        nodes))
      (should (seq-find (lambda (edge)
                          (and (equal (plist-get edge :from) "armory:.")
                               (equal (plist-get edge :to) "agent:cto")
                               (eq (plist-get edge :kind) 'contains)))
                        edges))
      (should (seq-find (lambda (edge)
                          (and (equal (plist-get edge :from) "agent:cto")
                               (equal (plist-get edge :to) "job:cto/weekly-review")
                               (eq (plist-get edge :kind) 'owns)))
                        edges)))))

(ert-deftest ogent-armory-build-graph-projects-conversation-nodes ()
  "The armory graph projects canonical conversation records as nodes."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (ogent-armory-conversation-create
     dir '(:id "conv-parent" :agent "cto" :title "Parent Run"))
    (ogent-armory-conversation-create
     dir '(:id "conv-orphan" :title "Orphan Run"))
    (let* ((graph (ogent-armory-build-graph dir))
           (nodes (plist-get graph :nodes))
           (edges (plist-get graph :edges))
           (node (seq-find (lambda (node)
                             (equal (plist-get node :id)
                                    "conversation:conv-parent"))
                           nodes)))
      (should node)
      (should (eq (plist-get node :kind) 'conversation))
      (should (equal (plist-get node :label) "Parent Run"))
      (should (string-suffix-p
               "/.agents/.conversations/conv-parent/index.org"
               (plist-get node :path)))
      (should (equal (plist-get (plist-get node :data) :agent) "cto"))
      (should (seq-find (lambda (edge)
                          (and (equal (plist-get edge :from) "agent:cto")
                               (equal (plist-get edge :to)
                                      "conversation:conv-parent")
                               (eq (plist-get edge :kind) 'owns)))
                        edges))
      (should (seq-find (lambda (edge)
                          (and (equal (plist-get edge :from) "armory:.")
                               (equal (plist-get edge :to)
                                      "conversation:conv-orphan")
                               (eq (plist-get edge :kind) 'contains)))
                        edges)))))

(ert-deftest ogent-armory-build-graph-links-conversation-parent-tasks ()
  "Conversations with a parent task gain parent edges between task nodes."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (ogent-armory-conversation-create
     dir '(:id "conv-parent" :agent "cto" :title "Parent Run"))
    (ogent-armory-conversation-create
     dir '(:id "conv-child" :agent "cto" :title "Child Run"
               :parent-task "conv-parent"))
    (let ((edges (plist-get (ogent-armory-build-graph dir) :edges)))
      (should (seq-find (lambda (edge)
                          (and (equal (plist-get edge :from)
                                      "conversation:conv-parent")
                               (equal (plist-get edge :to)
                                      "conversation:conv-child")
                               (eq (plist-get edge :kind) 'parent)))
                        edges)))))

(ert-deftest ogent-armory-build-graph-links-issue-parents ()
  "Issue link records with a parent issue gain parent edges."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory--write-file
     (expand-file-name "epic.org" dir)
     (concat "#+title: Epic\n\n* Epic\n"
             (ogent-armory--format-properties
              '(("OGENT_ISSUE_ID" . "ogent-100")))
             "\n"))
    (ogent-armory--write-file
     (expand-file-name "child.org" dir)
     (concat "#+title: Child\n\n* Child\n"
             (ogent-armory--format-properties
              '(("OGENT_ISSUE_ID" . "ogent-101")
                ("OGENT_ISSUE_PARENT" . "ogent-100")))
             "\n"))
    (let* ((graph (ogent-armory-build-graph dir))
           (nodes (plist-get graph :nodes))
           (edges (plist-get graph :edges)))
      (dolist (id '("issue:ogent-100" "issue:ogent-101"))
        (should (seq-find (lambda (node)
                            (equal (plist-get node :id) id))
                          nodes)))
      (should (seq-find (lambda (edge)
                          (and (equal (plist-get edge :from) "issue:ogent-100")
                               (equal (plist-get edge :to) "issue:ogent-101")
                               (eq (plist-get edge :kind) 'parent)))
                        edges)))))

(ert-deftest ogent-armory-build-graph-ingests-br-export-parents ()
  "Parent edges arrive end-to-end from the project's br JSONL export.
Issue-link records carry only OGENT_ISSUE_ID; the parent id resolves
at build time from `.beads/issues.jsonl'.  A record's own
OGENT_ISSUE_PARENT property still wins over the export."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-test--write-issues-jsonl
     dir
     ogent-armory-test--issues-jsonl-epic
     ogent-armory-test--issues-jsonl-child
     ogent-armory-test--issues-jsonl-pinned)
    (ogent-armory-test--write-issue-link
     dir "epic.org" '(("OGENT_ISSUE_ID" . "ogent-100")))
    (ogent-armory-test--write-issue-link
     dir "child.org" '(("OGENT_ISSUE_ID" . "ogent-101")))
    (ogent-armory-test--write-issue-link
     dir "pinned.org" '(("OGENT_ISSUE_ID" . "ogent-102")
                        ("OGENT_ISSUE_PARENT" . "ogent-100")))
    (let ((graph (ogent-armory-build-graph dir)))
      (should (ogent-armory-test--parent-edge-p
               graph "issue:ogent-100" "issue:ogent-101"))
      (should (ogent-armory-test--parent-edge-p
               graph "issue:ogent-100" "issue:ogent-102"))
      (should-not (ogent-armory-test--parent-edge-p
                   graph "issue:ogent-999" "issue:ogent-102")))))

(ert-deftest ogent-armory-build-graph-degrades-without-usable-issues-jsonl ()
  "Missing and malformed br exports never break the graph build.
With no export, issue-link records without parent properties yield
no parent edges; a later export containing garbage lines still
contributes the edges its well-formed line describes."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-test--write-issue-link
     dir "epic.org" '(("OGENT_ISSUE_ID" . "ogent-100")))
    (ogent-armory-test--write-issue-link
     dir "child.org" '(("OGENT_ISSUE_ID" . "ogent-101")))
    (should-not (ogent-armory-test--parent-edge-p
                 (ogent-armory-build-graph dir)
                 "issue:ogent-100" "issue:ogent-101"))
    (ogent-armory-test--write-issues-jsonl
     dir
     "{\"id\":\"ogent-0aa\",\"title\":\"truncated"
     "not json at all"
     ogent-armory-test--issues-jsonl-child
     "[]")
    (should (ogent-armory-test--parent-edge-p
             (ogent-armory-build-graph dir)
             "issue:ogent-100" "issue:ogent-101"))))

(ert-deftest ogent-armory-build-graph-tracks-issues-jsonl-rewrites ()
  "An external br flush refreshes the cached graph without FORCE.
The freshness stamp covers `.beads/issues.jsonl' mtime and size, so
a rewrite dropping the parent-child dependency invalidates the
cached graph even though no Org file changed and no in-Emacs
invalidation ran."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-test--write-issue-link
     dir "epic.org" '(("OGENT_ISSUE_ID" . "ogent-100")))
    (ogent-armory-test--write-issue-link
     dir "child.org" '(("OGENT_ISSUE_ID" . "ogent-101")))
    (ogent-armory-test--write-issues-jsonl
     dir
     ogent-armory-test--issues-jsonl-epic
     ogent-armory-test--issues-jsonl-child)
    (should (ogent-armory-test--parent-edge-p
             (ogent-armory-build-graph dir)
             "issue:ogent-100" "issue:ogent-101"))
    (ogent-armory-test--write-issues-jsonl
     dir
     ogent-armory-test--issues-jsonl-epic)
    (should-not (ogent-armory-test--parent-edge-p
                 (ogent-armory-build-graph dir)
                 "issue:ogent-100" "issue:ogent-101"))))

(ert-deftest ogent-armory-build-graph-legacy-fixture-keeps-old-kinds ()
  "Fixtures without conversations or parents produce only the old kinds."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (ogent-armory-write-job
     dir "cto"
     '(:id "weekly-review" :name "Weekly Review" :enabled t)
     "Review notes.")
    (let ((session-dir (ogent-armory-sessions-directory dir "cto"))
          (app-file (expand-file-name "apps/dashboard/index.html" dir)))
      (make-directory session-dir t)
      (make-directory (file-name-directory app-file) t)
      (ogent-armory--write-file app-file "<!doctype html>")
      (ogent-armory--write-file
       (expand-file-name "failed.org" session-dir)
       (concat "#+title: Failed\n\n* FAILED Failed\n"
               (ogent-armory--format-properties
                '(("OGENT_SESSION" . t)
                  ("OGENT_AGENT" . "cto")
                  ("OGENT_JOB_ID" . "weekly-review")
                  ("OGENT_APP_PATHS" . "apps/dashboard")))
               "\n"))
      (ogent-armory--write-file
       (expand-file-name "issue-link.org" dir)
       (concat "#+title: Issue Link\n\n* Issue Link\n"
               (ogent-armory--format-properties
                '(("OGENT_ISSUE_ID" . "ogent-123")
                  ("OGENT_ASSIGNED_WORKER" . "cto")))
               "\n")))
    (let* ((graph (ogent-armory-build-graph dir))
           (nodes (plist-get graph :nodes))
           (edges (plist-get graph :edges)))
      (dolist (node nodes)
        (should (memq (plist-get node :kind)
                      '(armory agent job session app issue))))
      (dolist (edge edges)
        (should (memq (plist-get edge :kind)
                      '(contains owns scheduled-by produced archived-from
                                 failed-from linked-issue assigned-worker)))))))

(ert-deftest ogent-armory-job-metadata-and-archive-preserve-org-body ()
  "Job metadata edits update the property drawer without rewriting body text."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (ogent-armory-write-job
     dir "cto"
     '(:id "weekly-review"
           :name "Weekly Review"
           :cron "0 9 * * 1"
           :provider "claude"
           :model "sonnet"
           :workspace "engineering"
           :tags ("strategy" "weekly")
           :enabled t)
     "Review architecture notes.\n\nManual edits stay here.")
    (ogent-armory-update-job-property dir "cto" "weekly-review" "OGENT_ENABLED" "nil")
    (ogent-armory-update-job-property dir "cto" "weekly-review" "OGENT_MODEL" "opus")
    (let ((job (ogent-armory-read-job dir "cto" "weekly-review"))
          (content (ogent-armory-test--slurp
                    (ogent-armory-job-file dir "cto" "weekly-review"))))
      (should-not (plist-get job :enabled))
      (should (equal (plist-get job :provider) "claude"))
      (should (equal (plist-get job :model) "opus"))
      (should (equal (plist-get job :workspace) "engineering"))
      (should (equal (plist-get job :tags) '("strategy" "weekly")))
      (should (string-match-p "Manual edits stay here" content)))))

(ert-deftest ogent-armory-job-validation-reports-friendly-errors ()
  "Malformed job metadata reports all user-fixable errors."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (ogent-armory-write-job
     dir "cto"
     '(:id "weekly-review"
           :name "Weekly Review"
           :cron "bad cron"
           :enabled t)
     "Review architecture notes.")
    (ogent-armory-update-job-property
     dir "cto" "weekly-review" "OGENT_ENABLED" "maybe")
    (let* ((job (ogent-armory-read-job dir "cto" "weekly-review"))
           (error (should-error (ogent-armory-validate-job job)
                                :type 'user-error))
           (message (cadr error)))
      (should (string-match-p "Malformed Armory job metadata" message))
      (should (string-match-p "OGENT_ENABLED" message))
      (should (string-match-p "OGENT_CRON" message)))))

(ert-deftest ogent-armory-session-detail-parses-transcript-sections ()
  "Conversation detail parsing extracts prompt, output, error, and tool blocks."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (let* ((session-dir (ogent-armory-sessions-directory dir "cto"))
           (file (expand-file-name "failed.org" session-dir)))
      (make-directory session-dir t)
      (ogent-armory--write-file
       file
       (concat
        "#+title: Failed Run\n\n"
        "* FAILED Failed Run\n"
        (ogent-armory--format-properties
         '(("OGENT_SESSION" . t)
           ("OGENT_AGENT" . "cto")
           ("OGENT_PROVIDER" . "codex")
           ("OGENT_MODEL" . "gpt-5.4")
           ("OGENT_JOB_ID" . "weekly-review")
           ("OGENT_EXIT_STATUS" . 1)
           ("OGENT_DURATION" . "3.2s")
           ("OGENT_WORKSPACE" . "/tmp")
           ("OGENT_FINISHED" . "2026-05-04T09:00:00-0700")))
        "\n** Prompt\n#+begin_src text\nCheck the plan.\n#+end_src\n"
        "\n** Output\n#+begin_src text\nNope.\n#+end_src\n"
        "\n** Tool\n#+begin_tool shell :status failed\nexit 1\n#+end_tool\n"
        "\n** Error\n#+begin_src text\nBoom.\n#+end_src\n"))
      (let ((detail (ogent-armory-session-detail file "cto")))
        (should (equal (plist-get detail :status) "FAILED"))
        (should (equal (plist-get detail :duration) "3.2s"))
        (should (string-match-p "Check the plan" (plist-get detail :prompt)))
        (should (string-match-p "Nope" (plist-get detail :output)))
        (should (string-match-p "Boom" (plist-get detail :error)))
        (should (= 1 (length (plist-get detail :tools))))))))

(ert-deftest ogent-armory-session-detail-treats-success-error-as-trace ()
  "Older successful transcripts with Error sections read as runtime traces."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (let* ((session-dir (ogent-armory-sessions-directory dir "cto"))
           (file (expand-file-name "successful.org" session-dir)))
      (make-directory session-dir t)
      (ogent-armory--write-file
       file
       (concat
        "#+title: Successful Run\n\n"
        "* DONE Successful Run\n"
        (ogent-armory--format-properties
         '(("OGENT_SESSION" . t)
           ("OGENT_AGENT" . "cto")
           ("OGENT_PROVIDER" . "codex")
           ("OGENT_EXIT_STATUS" . 0)
           ("OGENT_FINISHED" . "2026-05-04T09:00:00-0700")))
        "\n** Prompt\n#+begin_src text\nCheck the plan.\n#+end_src\n"
        "\n** Output\n#+begin_src text\nDone.\n#+end_src\n"
        "\n** Error\n#+begin_src text\nCodex trace.\n#+end_src\n"))
      (let ((detail (ogent-armory-session-detail file "cto")))
        (should-not (plist-get detail :error))
        (should (string-match-p "Codex trace"
                                (plist-get detail :runtime-trace)))))))

(ert-deftest ogent-armory-session-detail-keeps-src-block-headings-in-trace ()
  "Runtime trace parsing survives Org-looking text inside the log."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (let* ((session-dir (ogent-armory-sessions-directory dir "cto"))
           (file (expand-file-name "successful.org" session-dir)))
      (make-directory session-dir t)
      (ogent-armory--write-file
       file
       (concat
        "#+title: Successful Run\n\n"
        "* DONE Successful Run\n"
        (ogent-armory--format-properties
         '(("OGENT_SESSION" . t)
           ("OGENT_AGENT" . "cto")
           ("OGENT_PROVIDER" . "codex")
           ("OGENT_EXIT_STATUS" . 0)
           ("OGENT_FINISHED" . "2026-05-04T09:00:00-0700")))
        "\n** Prompt\n#+begin_src text\nCheck the plan.\n#+end_src\n"
        "\n** Output\n#+begin_src text\nDone.\n#+end_src\n"
        "\n** Runtime Trace\n#+begin_src text\n"
        "first line\n"
        "** Output\n"
        "#+begin_src text\n"
        "inner block text\n"
        ",#+end_src\n"
        "last line\n"
        "#+end_src\n"))
      (let ((trace (plist-get (ogent-armory-session-detail file "cto")
                              :runtime-trace)))
        (should (string-prefix-p "first line" trace))
        (should (string-match-p "inner block text" trace))
        (should (string-match-p "last line" trace))
        (should-not (string-prefix-p "#+begin_src" trace))))))

(ert-deftest ogent-armory-session-detail-keeps-legacy-failed-error ()
  "Older failed transcripts without exit status keep Error sections as errors."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto" :name "CTO" :role "Architecture")
     "Maintain architecture.")
    (let* ((session-dir (ogent-armory-sessions-directory dir "cto"))
           (file (expand-file-name "failed.org" session-dir)))
      (make-directory session-dir t)
      (ogent-armory--write-file
       file
       (concat
        "#+title: Failed Run\n\n"
        "* FAILED Failed Run\n"
        (ogent-armory--format-properties
         '(("OGENT_SESSION" . t)
           ("OGENT_AGENT" . "cto")
           ("OGENT_PROVIDER" . "codex")
           ("OGENT_FINISHED" . "2026-05-04T09:00:00-0700")))
        "\n** Output\n#+begin_src text\nNope.\n#+end_src\n"
        "\n** Error\n#+begin_src text\nProvider failed.\n#+end_src\n"))
      (let ((detail (ogent-armory-session-detail file "cto")))
        (should (string-match-p "Provider failed"
                                (plist-get detail :error)))
        (should-not (plist-get detail :runtime-trace))))))

(ert-deftest ogent-armory-search-filters-kind-agent-status-tag-and-archive ()
  "Armory search narrows matches by record metadata."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto"
             :name "CTO"
             :role "Architecture"
             :tags ("strategy"))
     "Searchable strategy text.")
    (ogent-armory-write-agent
     dir
     '(:slug "editor"
             :name "Editor"
             :role "Writing"
             :tags ("docs"))
     "Searchable docs text.")
    (ogent-armory-write-job
     dir "cto"
     '(:id "weekly-review"
           :name "Weekly Review"
           :tags ("strategy")
           :enabled t)
     "Searchable job text.")
    (let ((agent-results (ogent-armory-search-records
                          dir "Searchable" :kind 'agent :agent "cto"))
          (tag-results (ogent-armory-search-records
                        dir "Searchable" :tag "strategy")))
      (should (= 1 (length agent-results)))
      (should (equal (plist-get (car agent-results) :agent) "cto"))
      (should (= 2 (length tag-results)))
      (dolist (result tag-results)
        (should (member "strategy" (plist-get result :tags)))))))

(ert-deftest ogent-armory-search-includes-canonical-conversations ()
  "Armory search indexes canonical conversation index files."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (let ((file (ogent-armory-conversation-create
                 dir
                 '(:id "conv-1"
                       :title "Quarterly zanzibar review"
                       :agent "cto"
                       :status "completed"))))
      (let ((results (ogent-armory-search-records dir "zanzibar")))
        (should results)
        (dolist (result results)
          (should (eq (plist-get result :kind) 'conversation))
          (should (equal (plist-get result :path) file)))))))

(ert-deftest ogent-armory-search-kind-filter-isolates-conversations ()
  "Kind filters separate conversation records from agent records."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto"
             :name "CTO"
             :role "Architecture")
     "Shared zanzibar marker in agent notes.")
    (ogent-armory-conversation-create
     dir
     '(:id "conv-1"
           :title "Shared zanzibar marker conversation"
           :agent "cto"))
    (let ((conversation-results (ogent-armory-search-records
                                 dir "zanzibar" :kind 'conversation))
          (agent-results (ogent-armory-search-records
                          dir "zanzibar" :kind 'agent)))
      (should conversation-results)
      (dolist (result conversation-results)
        (should (eq (plist-get result :kind) 'conversation)))
      (should agent-results)
      (dolist (result agent-results)
        (should (eq (plist-get result :kind) 'agent))))))

(ert-deftest ogent-armory-search-works-without-conversation-store ()
  "Search succeeds when .agents/.conversations does not exist."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory--write-file
     (expand-file-name "notes.org" dir)
     "#+title: Notes\n\n* Notes\nLoose zanzibar note.\n")
    (should-not (file-directory-p
                 (expand-file-name ".agents/.conversations" dir)))
    (let ((results (ogent-armory-search-records dir "zanzibar")))
      (should (= 1 (length results)))
      (should (eq (plist-get (car results) :kind) 'org)))))

(ert-deftest ogent-armory-record-metadata-classifies-specific-records ()
  "Record metadata does not mistake jobs or sessions for agents."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto"
             :name "CTO"
             :role "Architecture"
             :provider "codex")
     "Keep the plan direct.")
    (ogent-armory-write-job
     dir "cto"
     '(:id "weekly-review"
           :name "Weekly Review"
           :enabled t)
     "Find risks.")
    (let ((session-file (expand-file-name
                         "20260504T120000-run.org"
                         (ogent-armory-sessions-directory dir "cto"))))
      (ogent-armory--write-file
       session-file
       (concat
        "#+title: CTO Run\n\n"
        "* DONE CTO Run\n"
        ":PROPERTIES:\n"
        ":OGENT_SESSION: t\n"
        ":OGENT_AGENT: cto\n"
        ":OGENT_EXIT_STATUS: 0\n"
        ":END:\n"))
      (should (eq (ogent-armory-record-kind
                   (ogent-armory-agent-file dir "cto"))
                  'agent))
      (should (equal (plist-get
                      (ogent-armory-record-metadata
                       (ogent-armory-agent-file dir "cto"))
                      :agent)
                     "cto"))
      (should (eq (ogent-armory-record-kind
                   (ogent-armory-job-file dir "cto" "weekly-review"))
                  'job))
      (should (eq (ogent-armory-record-kind session-file) 'session)))))

(ert-deftest ogent-armory-list-apps-includes-linked-state-artifacts ()
  "Session-linked app artifacts under Armory state are discoverable."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Company" :kind "root" :create-editor nil)
    (ogent-armory-write-agent
     dir
     '(:slug "cto"
             :name "CTO"
             :role "Architecture"
             :provider "codex")
     "Keep the plan direct.")
    (let* ((app-dir ".armory-state/dogfood-app")
           (app-file (expand-file-name "index.html" (expand-file-name app-dir dir)))
           (session-file (expand-file-name
                          "20260504T120000-run.org"
                          (ogent-armory-sessions-directory dir "cto"))))
      (ogent-armory--write-file app-file "<!doctype html>")
      (ogent-armory--write-file
       session-file
       (concat
        "#+title: CTO Run\n\n"
        "* DONE CTO Run\n"
        ":PROPERTIES:\n"
        ":OGENT_SESSION: t\n"
        ":OGENT_AGENT: cto\n"
        ":OGENT_EXIT_STATUS: 0\n"
        ":OGENT_APP_PATHS: .armory-state/dogfood-app\n"
        ":END:\n"))
      (let ((app (car (ogent-armory-list-apps dir))))
        (should app)
        (should (equal (plist-get app :label) app-dir))
        (should (equal (plist-get app :agent) "cto"))
        (should (equal (plist-get app :session-id)
                       "20260504T120000-run"))))))

(ert-deftest ogent-armory-import-preserves-colliding-records ()
  "Keep existing imports when several source names normalize to one slug."
  (ogent-armory-test-with-temp-dir root
    (let ((first (expand-file-name "imports/notes.org" root))
          (source (expand-file-name "Notes.txt" root)))
      (ogent-armory--write-file first "Customized")
      (ogent-armory--write-file source "Second")
      (let ((second (plist-get (ogent-armory--import-record root source) :path)))
        (should (equal second (expand-file-name "imports/notes-2.org" root)))
        (should (equal (ogent-armory-test--slurp first) "Customized"))
        (should (string-match-p "Second" (ogent-armory-test--slurp second)))
        (should (equal (ogent-armory--import-target-file root "notes.md")
                       (expand-file-name "imports/notes-3.org" root)))))))

(ert-deftest ogent-armory-import-artifacts-writes-org-records ()
  "Importing Markdown, HTML, and text artifacts creates durable Org records."
  (ogent-armory-test-with-temp-dir dir
    (let ((source (expand-file-name "incoming" dir))
          (root (expand-file-name "armory" dir)))
      (make-directory source t)
      (ogent-armory--write-file
       (expand-file-name "notes.md" source)
       "# Notes\n\nUseful Armory material.")
      (ogent-armory--write-file
       (expand-file-name "page.html" source)
       "<!doctype html><title>App</title>")
      (ogent-armory--write-file
       (expand-file-name "plain.txt" source)
       "Plain text material.")
      (ogent-armory-scaffold root "Company" :kind "root" :create-editor nil)
      (let ((records (ogent-armory-import-artifacts root source)))
        (should (= 3 (length records)))
        (dolist (record records)
          (should (string-suffix-p ".org" (plist-get record :path)))
          (should (file-exists-p (plist-get record :path))))
        (should (file-exists-p (expand-file-name "notes.md" source)))
        (should-not (directory-files-recursively root "\\.md\\'"))
        (should (string-match-p
                 "\\* Notes"
                 (ogent-armory-test--slurp
                  (expand-file-name "imports/notes.org" root))))))))

;;; Org TODO keyword registration

(ert-deftest ogent-armory-todo-sequence-orders-active-and-done ()
  "The TODO sequence puts RUNNING active and FAILED after the bar."
  (let ((seq (ogent-armory--todo-sequence)))
    (should (equal (car seq) "TODO"))
    (should (member "RUNNING(r)" seq))
    (let ((bar (cl-position "|" seq :test #'equal)))
      (should bar)
      ;; RUNNING before the bar (active), FAILED after (done-type).
      (should (< (cl-position "RUNNING(r)" seq :test #'equal) bar))
      (should (> (cl-position "FAILED(f)" seq :test #'equal) bar)))))

(ert-deftest ogent-armory-scaffold-index-declares-todo-keywords ()
  "A scaffolded armory index carries a #+TODO: line with its states."
  (ogent-armory-test-with-temp-dir dir
    (ogent-armory-scaffold dir "Acme" :kind "root" :create-editor nil)
    (let ((content (ogent-armory-test--slurp
                    (expand-file-name "index.org" dir))))
      (should (string-match-p "^#\\+TODO:.*RUNNING" content))
      (should (string-match-p "^#\\+TODO:.*FAILED" content)))))

(ert-deftest ogent-armory-register-todo-keywords-is-idempotent ()
  "Registering keywords adds the sequence once, even when called twice."
  (require 'org)
  (let ((org-todo-keywords (copy-tree '((sequence "TODO" "|" "DONE")))))
    (ogent-armory-register-todo-keywords)
    (ogent-armory-register-todo-keywords)
    (let ((seqs (cl-remove-if-not
                 (lambda (s) (member "RUNNING(r)" s))
                 org-todo-keywords)))
      (should (= (length seqs) 1))
      (should (member "FAILED(f)" (car seqs))))))

(provide 'ogent-armory-tests)

;;; ogent-armory-tests.el ends here
