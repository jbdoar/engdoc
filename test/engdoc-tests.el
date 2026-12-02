;;; engdoc-tests.el --- Tests for engdoc -*- lexical-binding: t; -*-

(require 'ert)
(require 'engdoc)

(ert-deftest engdoc-document-registrations-are-complete ()
  (dolist (entry engdoc-document-types)
    (let ((properties (cdr entry)))
      (dolist (property '(:filename :description :template :module
                          :exporter :outputs))
        (should (plist-get properties property)))
      (should (file-exists-p
               (expand-file-name (plist-get properties :template)
                                 engdoc-documents-directory))))))

(ert-deftest engdoc-creates-each-registered-document ()
  (let ((directory (make-temp-file "engdoc-test-" t)))
    (unwind-protect
        (dolist (entry engdoc-document-types)
          (let* ((type (car entry))
                 (filename (plist-get (cdr entry) :filename)))
            (engdoc-new-document type directory)
            (should (file-exists-p (expand-file-name filename directory)))))
      (dolist (buffer (buffer-list))
        (when-let* ((file (buffer-file-name buffer))
                    ((string-prefix-p directory file)))
          (kill-buffer buffer)))
      (delete-directory directory t))))

(ert-deftest engdoc-loads-each-exporter ()
  (dolist (entry engdoc-document-types)
    (should (functionp (engdoc--load-document-type (car entry))))))

(ert-deftest engdoc-init-creates-records-directory ()
  (let ((directory (make-temp-file "engdoc-project-" t)))
    (unwind-protect
        (progn
          ;; engdoc-init expects to create project.org in an otherwise empty dir.
          (engdoc-init directory)
          (should (file-directory-p (expand-file-name "records" directory)))
          (should (file-directory-p (expand-file-name "exports" directory))))
      (dolist (buffer (buffer-list))
        (when-let* ((file (buffer-file-name buffer))
                    ((string-prefix-p directory file)))
          (kill-buffer buffer)))
      (delete-directory directory t))))

(ert-deftest engdoc-reads-shared-metadata ()
  (let* ((file (expand-file-name "test/requirements.org" engdoc-directory))
         (metadata (engdoc-read-metadata file)))
    (should (equal (cdr (assoc "ENGDOC_PROJECT_ID" metadata)) "ENG-0001"))
    (should (equal (cdr (assoc "ENGDOC_DOCUMENT_ID" metadata))
                   "ENG-0001-REQ"))
    (should (equal (cdr (assoc "ENGDOC_STATUS" metadata)) "DRAFT"))))

(ert-deftest engdoc-resolves-default-profile-and-format ()
  (let* ((file (expand-file-name "test/project.org" engdoc-directory))
         (profile (engdoc-profile file))
         (arguments (engdoc-format-arguments file "BOM" "default")))
    (should (equal (plist-get profile :name) "default"))
    (should (file-exists-p
             (expand-file-name "profile.json" (plist-get profile :directory))))
    (should (equal (car arguments) "--format"))
    (should (member "default" arguments))))

(ert-deftest engdoc-export-transaction-preserves-old-set-on-failure ()
  (let ((directory (make-temp-file "engdoc-transaction-" t)))
    (unwind-protect
        (let ((first (expand-file-name "first.txt" directory))
              (second (expand-file-name "second.txt" directory)))
          (with-temp-file first (insert "old first"))
          (with-temp-file second (insert "old second"))
          (should-error
           (engdoc-with-export-transaction
            directory '("first.txt" "second.txt")
            (lambda (staging)
              (with-temp-file (expand-file-name "first.txt" staging)
                (insert "new first")))))
          (should (equal (with-temp-buffer
                           (insert-file-contents first)
                           (buffer-string))
                         "old first"))
          (should (equal (with-temp-buffer
                           (insert-file-contents second)
                           (buffer-string))
                         "old second")))
      (delete-directory directory t))))

(ert-deftest engdoc-export-transaction-replaces-complete-set ()
  (let ((directory (make-temp-file "engdoc-transaction-" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "artifact.txt" directory)
            (insert "old"))
          (engdoc-with-export-transaction
           directory '("artifact.txt")
           (lambda (staging)
             (with-temp-file (expand-file-name "artifact.txt" staging)
               (insert "new"))))
          (should (equal (with-temp-buffer
                           (insert-file-contents
                            (expand-file-name "artifact.txt" directory))
                           (buffer-string))
                         "new")))
      (delete-directory directory t))))

(defun engdoc-test--cleanup (directory)
  "Kill buffers visiting DIRECTORY and delete it."
  (dolist (buffer (buffer-list))
    (when-let* ((file (buffer-file-name buffer))
                ((string-prefix-p directory file)))
      (kill-buffer buffer)))
  (delete-directory directory t))

(ert-deftest engdoc-init-applies-identity-and-documents-inherit-it ()
  (let ((directory (make-temp-file "engdoc-project-" t))
        (identity '(:name "Widget Line" :id "ACME-0042" :author "J. Engineer")))
    (unwind-protect
        (progn
          (engdoc-init directory identity)
          (engdoc-add-document 'requirements directory)
          (dolist (pair '(("project.org" . "ACME-0042-PROJECT")
                          ("requirements.org" . "ACME-0042-REQ")))
            (let ((file (expand-file-name (car pair) directory)))
              (should (equal (engdoc-read-keyword file "ENGDOC_PROJECT_ID")
                             "ACME-0042"))
              (should (equal (engdoc-read-keyword file "ENGDOC_PROJECT_NAME")
                             "Widget Line"))
              (should (equal (engdoc-read-keyword file "AUTHOR")
                             "J. Engineer"))
              (should (equal (engdoc-read-keyword file "ENGDOC_DOCUMENT_ID")
                             (cdr pair))))))
      (engdoc-test--cleanup directory))))

(ert-deftest engdoc-set-project-identity-renames-whole-set ()
  (let ((directory (make-temp-file "engdoc-project-" t)))
    (unwind-protect
        (let ((requirements (expand-file-name "requirements.org" directory)))
          (engdoc-init directory)
          (engdoc-add-document 'requirements directory)
          (with-temp-buffer
            (insert-file-contents requirements)
            (engdoc--set-keyword "ENGDOC_RELATED_DOCUMENTS"
                                 "ENG-0001-PROJECT, ENG-00011-X")
            (write-region nil nil requirements nil 'silent))
          (engdoc-set-project-identity
           directory '(:name "Renamed" :id "NEW-7"))
          (should (equal (engdoc-read-keyword requirements "ENGDOC_PROJECT_ID")
                         "NEW-7"))
          (should (equal (engdoc-read-keyword requirements "ENGDOC_DOCUMENT_ID")
                         "NEW-7-REQ"))
          (should (equal (engdoc-read-keyword requirements
                                              "ENGDOC_RELATED_DOCUMENTS")
                         "NEW-7-PROJECT, ENG-00011-X"))
          ;; Author is kept when the new identity omits it.
          (should (equal (engdoc-read-keyword requirements "AUTHOR")
                         "Engineering Team")))
      (engdoc-test--cleanup directory))))

(ert-deftest engdoc-rejects-invalid-project-id ()
  (should-error (engdoc--validate-identity '(:name "X" :id "bad id"))
                :type 'user-error))

(ert-deftest engdoc-python-prefers-repository-venv ()
  (let ((engdoc-python-interpreter nil)
        (local (expand-file-name ".venv/bin/python" engdoc-directory)))
    (when (file-executable-p local)
      (should (equal (engdoc-python) local)))
    (let ((engdoc-python-interpreter "/custom/python"))
      (should (equal (engdoc-python) "/custom/python")))))

(ert-deftest engdoc-process-failure-reports-output ()
  (let ((err (should-error
              (engdoc-run-process "sh" '("-c" "echo first; echo Unknown requirement REQ-X >&2; exit 3")
                                  "Probe"))))
    (should (string-match-p "Probe failed (exit status 3): Unknown requirement REQ-X"
                            (error-message-string err)))))

(ert-deftest engdoc-item-summaries-render-controlled-properties ()
  (with-temp-buffer
    (org-mode)
    (insert "* Section\n\nIntro.\n\n** Check\n:PROPERTIES:\n"
            ":CUSTOM_ID: ATP-SYS-001\n:STATUS: DRAFT\n:REQUIREMENTS:\n"
            ":ACCEPTANCE_CRITERIA: A | B ≥ 2\n:CHECKLIST: t\n:END:\n\nMethod: Inspection.\n")
    (engdoc-insert-item-summaries 'latex)
    (let ((text (buffer-string)))
      (should (string-prefix-p "#+LATEX_HEADER: \\usepackage{array}\n" text))
      (should (string-match-p "| \\*ID\\* | ATP-SYS-001 |" text))
      (should (string-match-p "| \\*Acceptance Criteria\\* | A \\\\vert{} B ≥ 2 |" text))
      ;; Empty and hidden properties are omitted.
      (should-not (string-match-p "\\*Requirements\\*" text))
      (should-not (string-match-p "\\*Checklist\\*" text))
      ;; The table follows the drawer and precedes the body.
      (should (< (string-match "| \\*ID\\*" text)
                 (string-match "Method: Inspection" text)))
      ;; Headings without CUSTOM_ID are untouched.
      (should (= 1 (how-many "^| \\*ID\\*" (point-min) (point-max)))))))

(ert-deftest engdoc-item-summaries-skip-documents-without-items ()
  (with-temp-buffer
    (org-mode)
    (insert "* Plain\n\nText.\n")
    (engdoc-insert-item-summaries 'latex)
    (should (equal (buffer-string) "* Plain\n\nText.\n"))))

(ert-deftest engdoc-defaults-to-xelatex ()
  (let ((file (expand-file-name "test/requirements.org" engdoc-directory)))
    (should (equal (engdoc--profile-compiler file) "xelatex"))
    (let ((engdoc-latex-compiler "lualatex"))
      (should (equal (engdoc--profile-compiler file) "lualatex")))))

(provide 'engdoc-tests)
;;; engdoc-tests.el ends here
