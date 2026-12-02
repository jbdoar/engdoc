;;; engdoc.el --- Engineering documentation and project tooling for Org mode -*- lexical-binding: t; -*-

;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, project, org
;; Version: 0.1.0

;;; Commentary:

;; Engineering documentation and project tooling for Emacs Org mode.

;;; Code:

(require 'cl-lib)
(require 'org)
(require 'ox)
(require 'python)
(require 'seq)
(require 'json)

(defvar org-latex-compiler)
(defvar org-latex-classes)

(defgroup engdoc nil
  "Engineering documentation and project tooling."
  :group 'tools)

(defcustom engdoc-python-interpreter nil
  "Python interpreter override for engdoc.
When nil, use the repository-local .venv/bin/python when it exists,
otherwise `python-shell-interpreter'."
  :type '(choice (const :tag "Use Emacs Python" nil)
                 (file :tag "Python executable"))
  :group 'engdoc)

(defcustom engdoc-profile-directories
  (list (expand-file-name "profiles" (file-name-directory
                                      (or load-file-name buffer-file-name))))
  "Directories containing named engdoc presentation profiles.
Each profile is a directory containing profile.json.  A project's
.engdoc/profiles directory is searched first, then the directories
listed in the ENGDOC_PROFILE_PATH environment variable, then these.
Only profiles found outside the project may load Emacs Lisp."
  :type '(repeat directory)
  :group 'engdoc)

(defcustom engdoc-format-directories
  (list (expand-file-name "formats" (file-name-directory
                                     (or load-file-name buffer-file-name))))
  "Directories containing external artifact format adapters.
A project's .engdoc/formats directory is searched before these directories."
  :type '(repeat directory)
  :group 'engdoc)

(defconst engdoc-directory
  (file-name-directory
   (or load-file-name buffer-file-name))
  "Root directory of the engdoc package.")

(defun engdoc-python ()
  "Return the Python interpreter used by engdoc.
Prefer `engdoc-python-interpreter', then the repository-local virtual
environment created by `make setup', then `python-shell-interpreter'."
  (let ((local-python (expand-file-name ".venv/bin/python" engdoc-directory)))
    (or engdoc-python-interpreter
        (and (file-executable-p local-python) local-python)
        python-shell-interpreter)))

(defconst engdoc-documents-directory
  (expand-file-name "documents/" engdoc-directory)
  "Directory containing engdoc document definitions and templates.")

(defconst engdoc-metadata-fields
  '(("TITLE" . "Title")
    ("ENGDOC_PROJECT_NAME" . "Project Name")
    ("ENGDOC_PROJECT_ID" . "Project ID")
    ("ENGDOC_DOCUMENT_ID" . "Document ID")
    ("ENGDOC_REVISION" . "Revision")
    ("ENGDOC_STATUS" . "Status")
    ("AUTHOR" . "Author / Owner")
    ("ENGDOC_ISSUE_DATE" . "Issue Date")
    ("ENGDOC_RELATED_DOCUMENTS" . "Related Documents"))
  "Org keywords used as the shared engdoc metadata schema.")

(defvar engdoc--export-metadata nil
  "Dynamically bound metadata inserted into an Org export copy.")

(defvar engdoc--export-latex-header nil
  "Dynamically bound profile header inserted into a LaTeX export copy.")

(defvar engdoc--export-latex-class nil
  "Dynamically bound profile LaTeX class name for an export copy.")

(defun engdoc-insert-profile-latex-header (backend)
  "Insert the selected profile header when BACKEND is LaTeX-derived."
  (when (org-export-derived-backend-p backend 'latex)
    (goto-char (point-min))
    (when engdoc--export-latex-class
      (insert "#+LATEX_CLASS: " engdoc--export-latex-class "\n"))
    (when engdoc--export-latex-header
      ;; One keyword per line: a keyword's value ends at the newline.
      (dolist (line (split-string engdoc--export-latex-header "\n" t))
        (insert "#+LATEX_HEADER: " line "\n")))))

(defun engdoc-read-keyword (file keyword &optional default)
  "Read Org KEYWORD from FILE, returning DEFAULT when it is absent or empty."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let ((case-fold-search t))
      (if (re-search-forward
           (format "^#\\+%s:[ \t]*\\(.*?\\)[ \t]*$" (regexp-quote keyword))
           nil t)
          (let ((value (string-trim (match-string-no-properties 1))))
            (if (string-empty-p value) default value))
        default))))

(defun engdoc--named-resource-directory (file category name roots marker)
  "Resolve named resource NAME for CATEGORY relative to FILE and ROOTS.
MARKER must exist in the selected directory."
  (unless (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'" name)
    (error "Invalid engdoc %s name: %s" category name))
  (let* ((project-root (file-name-directory (expand-file-name file)))
         (search-roots (cons (expand-file-name
                              (format ".engdoc/%s" category) project-root)
                             roots))
         (directory
          (seq-find
           (lambda (root)
             (file-exists-p (expand-file-name marker
                                               (expand-file-name name root))))
           search-roots)))
    (unless directory
      (error "Unknown engdoc %s: %s" category name))
    (expand-file-name name directory)))

(defun engdoc--profile-search-directories ()
  "Return the non-project directories searched for named profiles.
Directories in ENGDOC_PROFILE_PATH come before `engdoc-profile-directories'."
  (append (mapcar #'expand-file-name
                  (split-string (or (getenv "ENGDOC_PROFILE_PATH") "")
                                path-separator t))
          engdoc-profile-directories))

(defun engdoc-profile (file)
  "Return the resolved presentation profile for FILE.
The result is a plist with :name, :directory, and :trusted.  A profile
is trusted when it comes from `engdoc--profile-search-directories'
rather than from the project's own .engdoc/profiles directory."
  (let* ((name (engdoc-read-keyword file "ENGDOC_PROFILE" "default"))
         (directory (engdoc--named-resource-directory
                     file "profiles" name (engdoc--profile-search-directories)
                     "profile.json"))
         (project-profiles (file-name-as-directory
                            (expand-file-name
                             ".engdoc/profiles"
                             (file-name-directory (expand-file-name file))))))
    (list :name name :directory directory
          :trusted (not (string-prefix-p project-profiles
                                         (file-name-as-directory directory))))))

(defun engdoc--profile-data (file)
  "Return FILE's resolved profile together with its parsed manifest."
  (let* ((profile (engdoc-profile file))
         (manifest (expand-file-name "profile.json"
                                     (plist-get profile :directory)))
         (data (with-temp-buffer
                 (insert-file-contents manifest)
                 (json-parse-buffer :object-type 'alist
                                    :array-type 'list))))
    (plist-put profile :data data)))

(defun engdoc--latex-command-value (value)
  "Escape a controlled metadata VALUE for a simple LaTeX command argument."
  (let ((value (or value "")))
    (dolist (replacement '(("\\" . "\\textbackslash{}")
                           ("{" . "\\{") ("}" . "\\}")
                           ("#" . "\\#") ("$" . "\\$")
                           ("%" . "\\%") ("&" . "\\&")
                           ("_" . "\\_") ("^" . "\\^{}")
                           ("~" . "\\~{}")) value)
      (setq value (replace-regexp-in-string
                   (regexp-quote (car replacement)) (cdr replacement)
                   value t t)))))

(defun engdoc--profile-latex-header (file)
  "Return the LaTeX header configured by FILE's presentation profile."
  (let* ((profile (engdoc--profile-data file))
         (directory (plist-get profile :directory))
         (data (plist-get profile :data))
         (relative (alist-get 'latex_header data))
         (commands (alist-get 'latex_metadata_commands data))
         lines)
    (when relative
      (let ((header (expand-file-name relative directory)))
        (unless (file-regular-p header)
          (error "Profile LaTeX header does not exist: %s" header))
        (push (format "\\input{%s}" header) lines)))
    (dolist (mapping commands)
      (let* ((keyword (symbol-name (car mapping)))
             (command (cdr mapping))
             (value (engdoc-read-keyword file keyword "")))
        (unless (string-empty-p value)
          (push (format "\\%s{%s}" command
                        (engdoc--latex-command-value value)) lines))))
    (string-join (nreverse lines) "\n")))

(defcustom engdoc-latex-compiler "xelatex"
  "LaTeX compiler used for PDF exports unless a profile selects another.
XeLaTeX handles Unicode in engineering text (for example, the
characters \u2265, \u00b0, and \u00d7) without extra configuration."
  :type '(choice (const "xelatex") (const "lualatex") (const "pdflatex")
                 string)
  :group 'engdoc)

(defun engdoc--profile-compiler (file)
  "Return the LaTeX compiler selected by FILE's profile.
Fall back to `engdoc-latex-compiler'."
  (or (alist-get 'latex_compiler
                 (plist-get (engdoc--profile-data file) :data))
      engdoc-latex-compiler))

(defun engdoc--profile-process-environment (file)
  "Return a process environment with FILE's profile TeX paths applied."
  (let* ((profile (engdoc--profile-data file))
         (directory (plist-get profile :directory))
         (paths (alist-get 'texinputs (plist-get profile :data)))
         (resolved (mapcar (lambda (path) (expand-file-name path directory)) paths))
         (existing (or (getenv "TEXINPUTS") ""))
         (value (string-join (append resolved (list existing))
                             (if (characterp path-separator)
                                 (char-to-string path-separator)
                               path-separator))))
    (cons (concat "TEXINPUTS=" value) process-environment)))

(defun engdoc--profile-latex-class (file)
  "Return FILE's profile LaTeX class as (NAME . ORG-CLASS-ENTRY), or nil.
The profile's latex_class object names the class and gives its
documentclass line; sectioning commands are those of Org's article class."
  (let ((class (alist-get 'latex_class
                          (plist-get (engdoc--profile-data file) :data))))
    (when class
      (let ((name (alist-get 'name class))
            (header (alist-get 'header class)))
        (unless (and (stringp name) (stringp header))
          (error "Profile latex_class needs string name and header"))
        (cons name
              (cons name (cons header
                               (cddr (or (assoc "article" org-latex-classes)
                                         (error "Org has no article class"))))))))))

(defun engdoc--profile-export-filters (file)
  "Load FILE's profile Emacs Lisp and return its LaTeX export filters.
The result is a list of (VARIABLE . FUNCTIONS) pairs, where VARIABLE is
an `org-export-filter-NAME-functions' symbol.  Only trusted profiles may
name emacs_lisp files; see `engdoc-profile'."
  (let* ((profile (engdoc--profile-data file))
         (directory (plist-get profile :directory))
         (data (plist-get profile :data))
         (lisp (alist-get 'emacs_lisp data))
         (filters (alist-get 'export_filters data)))
    (when (and lisp (not (plist-get profile :trusted)))
      (error "Project profile %s may not load Emacs Lisp; install it in \
ENGDOC_PROFILE_PATH or `engdoc-profile-directories'"
             (plist-get profile :name)))
    (dolist (relative (if (stringp lisp) (list lisp) lisp))
      (let ((path (expand-file-name relative directory)))
        (unless (file-regular-p path)
          (error "Profile Emacs Lisp does not exist: %s" path))
        (load path nil t)))
    (mapcar
     (lambda (entry)
       (let ((variable (intern (format "org-export-filter-%s-functions"
                                       (car entry))))
             (functions (mapcar #'intern
                                (if (stringp (cdr entry))
                                    (list (cdr entry))
                                  (cdr entry)))))
         (unless (boundp variable)
           (error "Unknown Org export filter in profile: %s" (car entry)))
         (dolist (function functions)
           (unless (fboundp function)
             (error "Profile export filter is not defined: %s" function)))
         (cons variable functions)))
     filters)))

(defun engdoc--call-with-export-filters (filters thunk)
  "Call THUNK with FILTERS added to their Org export filter variables.
FILTERS is a list as returned by `engdoc--profile-export-filters'.
Functions already present (for example, enabled globally) are not added
again, so no filter runs twice."
  (cl-progv (mapcar #'car filters)
      (mapcar (lambda (filter)
                (let ((current (symbol-value (car filter))))
                  (append current
                          (seq-remove (lambda (f) (memq f current))
                                      (cdr filter)))))
              filters)
    (funcall thunk)))

(defun engdoc-format-arguments (file format-kind format-name)
  "Return CLI arguments resolving FORMAT-KIND and FORMAT-NAME for FILE."
  (unless (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'" format-name)
    (error "Invalid engdoc %s format name: %s" format-kind format-name))
  (let ((project-root (file-name-directory (expand-file-name file))))
    (append (list "--format" format-name)
            (cl-mapcan
             (lambda (directory) (list "--format-directory" directory))
             (cons (expand-file-name ".engdoc/formats" project-root)
                   engdoc-format-directories)))))

(defun engdoc-read-metadata (file)
  "Return shared document metadata keywords read from Org FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (let (metadata)
      (dolist (field engdoc-metadata-fields (nreverse metadata))
        (goto-char (point-min))
        (let ((regexp (format "^#\\+%s:[ \t]*\\(.*?\\)[ \t]*$"
                              (regexp-quote (car field)))))
          (push (cons (car field)
                      (if (re-search-forward regexp nil t)
                          (match-string-no-properties 1)
                        ""))
                metadata))))))

(defun engdoc--org-table-value (value)
  "Make VALUE safe for use in a simple Org table cell."
  (replace-regexp-in-string "|" "\\vert{}" (or value "") t t))

(defun engdoc-insert-export-metadata (_backend)
  "Insert document-control metadata into an Org export copy."
  (when engdoc--export-metadata
    (goto-char (point-min))
    (when (re-search-forward org-heading-regexp nil t)
      (beginning-of-line)
      (insert "Document control:\n\n| Field | Value |\n|---+---|\n")
      (dolist (field engdoc-metadata-fields)
        (let ((value (cdr (assoc (car field) engdoc--export-metadata))))
          (when (and value (not (string-empty-p value)))
            (insert (format "| %s | %s |\n"
                            (cdr field) (engdoc--org-table-value value))))))
      (insert "\n"))))

(defcustom engdoc-hidden-item-properties '("VISIBILITY" "CHECKLIST")
  "Property names never rendered in a controlled item's export summary."
  :type '(repeat string)
  :group 'engdoc)

(defun engdoc--property-label (name)
  "Return a readable label for property NAME, such as Acceptance Criteria."
  (if (string= name "CUSTOM_ID")
      "ID"
    (mapconcat (lambda (word)
                 (if (member word '("ID" "PN" "MPN" "QTY" "UPH"))
                     word
                   (capitalize word)))
               (split-string name "_" t)
               " ")))

(defun engdoc--item-properties ()
  "Return the current heading's drawer properties as an ordered alist.
Return nil when the heading has no property drawer."
  (save-excursion
    (org-back-to-heading t)
    (let ((limit (save-excursion (outline-next-heading) (point)))
          (properties nil))
      (when (re-search-forward "^[ \t]*:PROPERTIES:[ \t]*$" limit t)
        (forward-line)
        (while (and (< (point) limit)
                    (not (looking-at-p "^[ \t]*:END:[ \t]*$")))
          (when (looking-at "^[ \t]*:\\([^:+ \t\n]+\\)\\+?:[ \t]*\\(.*?\\)[ \t]*$")
            (push (cons (upcase (match-string-no-properties 1))
                        (match-string-no-properties 2))
                  properties))
          (forward-line)))
      (nreverse properties))))

(defun engdoc--item-summary-table (properties &optional hidden)
  "Return Org table text summarizing controlled item PROPERTIES.
Properties named in HIDDEN or `engdoc-hidden-item-properties' are omitted."
  (let* ((id (cdr (assoc "CUSTOM_ID" properties)))
         (rows (cons (cons "CUSTOM_ID" id)
                     (seq-remove
                      (lambda (pair)
                        (or (string= (car pair) "CUSTOM_ID")
                            (string-empty-p (cdr pair))
                            (member (car pair) hidden)
                            (member (car pair) engdoc-hidden-item-properties)))
                      properties))))
    (concat
     "\n#+ATTR_LATEX: :align >{\\raggedright\\arraybackslash}p{0.31\\linewidth}"
     ">{\\raggedright\\arraybackslash}p{0.61\\linewidth}\n"
     "#+ATTR_HTML: :class engdoc-item\n"
     "|-\n"
     (mapconcat (lambda (pair)
                  (format "| *%s* | %s |\n"
                          (engdoc--property-label (car pair))
                          (engdoc--org-table-value (cdr pair))))
                rows "")
     "|-\n\n")))

(defvar engdoc-document-types)

(defvar engdoc--export-compact-items nil
  "Dynamically bound compact-table layout for the document being exported.
See the :compact-items key in `engdoc-document-types'.")

(defun engdoc--compact-layout (file)
  "Return the :compact-items layout registered for FILE's document type."
  (let ((name (file-name-nondirectory file)))
    (plist-get (cdr (seq-find (lambda (entry)
                                (equal (plist-get (cdr entry) :filename) name))
                              engdoc-document-types))
               :compact-items)))

(defun engdoc--simple-item-p ()
  "Return non-nil when the heading at point is a simple controlled item.
A simple item has a CUSTOM_ID, no subheadings, and no body text apart
from its drawers, blank lines, and comments."
  (save-excursion
    (org-back-to-heading t)
    (let ((level (org-outline-level))
          (end (save-excursion (outline-next-heading) (point))))
      (and (assoc "CUSTOM_ID" (engdoc--item-properties))
           (not (save-excursion
                  (end-of-line)
                  (and (re-search-forward org-outline-regexp-bol nil t)
                       (> (org-outline-level) level))))
           (progn
             (org-end-of-meta-data t)
             (string-match-p
              "\\`\\(?:[ \t]*\\(?:#\\(?:[ \t].*\\)?\\)?\n\\)*[ \t]*\\'"
              (buffer-substring-no-properties (min (point) end) end)))))))

(defun engdoc--compact-table (items layout)
  "Return Org text rendering simple ITEMS as one table according to LAYOUT.
ITEMS is a list of (TITLE . PROPERTIES).  LAYOUT is a plist: :title is
the title column label and :columns lists properties shown as columns
when any item sets them.  LAYOUT's :hide lists properties left out of
detailed items' summaries."
  (let* ((value (lambda (item name) (or (cdr (assoc name (cdr item))) "")))
         (columns (seq-filter
                   (lambda (name)
                     (seq-some (lambda (item)
                                 (not (string-empty-p (funcall value item name))))
                               items))
                   (plist-get layout :columns)))
         (weights (mapcar (lambda (name)
                            (if (string= name "ACCEPTANCE_CRITERIA") 1.5 1.0))
                          columns))
         (total (apply #'+ 0.0 weights))
         ;; The p-column widths plus cell padding span the full line.
         (widths (append (list 0.15 0.25)
                         (mapcar (lambda (w) (* 0.50 (/ w (max total 1.0))))
                                 weights)))
         (row (lambda (cells)
                (concat "| " (mapconcat #'engdoc--org-table-value cells " | ")
                        " |\n"))))
    (concat
     "#+ATTR_LATEX: :align "
     (mapconcat (lambda (w)
                  (format ">{\\raggedright\\arraybackslash}p{%.2f\\linewidth}" w))
                widths "")
     "\n#+ATTR_HTML: :class engdoc-items\n"
     (funcall row (append (list "ID" (or (plist-get layout :title) "Item"))
                          (mapcar #'engdoc--property-label columns)))
     "|-\n"
     (mapconcat
      (lambda (item)
        (funcall row (append (list (funcall value item "CUSTOM_ID") (car item))
                             (mapcar (lambda (name) (funcall value item name))
                                     columns))))
      items "")
     "\n")))

(defun engdoc--compact-simple-items (layout)
  "Replace runs of sibling simple items with tables according to LAYOUT.
Return non-nil when any table was inserted."
  (let ((found nil))
    (goto-char (point-min))
    (while (re-search-forward org-outline-regexp-bol nil t)
      (beginning-of-line)
      (if (not (engdoc--simple-item-p))
          (end-of-line)
        (let ((start (point))
              (level (org-outline-level))
              (end nil)
              (items nil))
          (while (not end)
            (push (cons (org-get-heading t t t t) (engdoc--item-properties))
                  items)
            (end-of-line)
            (cond ((not (re-search-forward org-outline-regexp-bol nil t))
                   (setq end (point-max)))
                  ((progn (beginning-of-line)
                          (not (and (= (org-outline-level) level)
                                    (engdoc--simple-item-p))))
                   (setq end (point)))))
          (delete-region start end)
          (goto-char start)
          (insert (engdoc--compact-table (nreverse items) layout))
          (setq found t))))
    found))

(defun engdoc-insert-item-summaries (_backend)
  "Render each controlled item's properties in an Org export copy.
A controlled item is a heading whose property drawer has a CUSTOM_ID.
Property drawers are not exported, so their identifiers, criteria, and
trace links are inserted as a visible table beneath the heading.  When
the document type registers a :compact-items layout, runs of simple
items are first rendered together as one table instead."
  (let ((found (and engdoc--export-compact-items
                    (engdoc--compact-simple-items engdoc--export-compact-items))))
    (goto-char (point-max))
    (while (re-search-backward org-heading-regexp nil t)
      (let ((properties (engdoc--item-properties)))
        (when (assoc "CUSTOM_ID" properties)
          (setq found t)
          (save-excursion
            (org-end-of-meta-data t)
            (unless (bolp) (insert "\n"))
            (insert (engdoc--item-summary-table
                     properties
                     (plist-get engdoc--export-compact-items :hide)))))))
    (when found
      ;; Column specifications use array's >{...} syntax.
      (goto-char (point-min))
      (insert "#+LATEX_HEADER: \\usepackage{array}\n"))))

(defun engdoc-export-org-pdf (file staging-directory basename)
  "Export Org FILE to BASENAME.tex and BASENAME.pdf in STAGING-DIRECTORY.
Return a list containing the absolute TeX and PDF filenames."
  (require 'ox-latex)
  (let* ((tex-file (expand-file-name (concat basename ".tex")
                                     staging-directory))
         (pdf-file (expand-file-name (concat basename ".pdf")
                                     staging-directory))
         (engdoc--export-metadata (engdoc-read-metadata file))
         (engdoc--export-compact-items (engdoc--compact-layout file))
         (engdoc--export-latex-header (engdoc--profile-latex-header file))
         (class (engdoc--profile-latex-class file))
         (engdoc--export-latex-class (car class))
         (org-latex-classes (if class
                                (cons (cdr class) org-latex-classes)
                              org-latex-classes))
         (filters (engdoc--profile-export-filters file))
         (org-latex-compiler (engdoc--profile-compiler file))
         (process-environment (engdoc--profile-process-environment file))
         (org-export-before-processing-functions
          (append (list #'engdoc-insert-profile-latex-header
                        #'engdoc-insert-item-summaries
                        #'engdoc-insert-export-metadata)
                  org-export-before-processing-functions)))
    (engdoc--call-with-export-filters
     filters
     (lambda ()
       (with-current-buffer (find-file-noselect file)
         (org-export-to-file 'latex tex-file))))
    (let ((default-directory staging-directory))
      (org-latex-compile tex-file))
    (engdoc-verify-outputs (list tex-file pdf-file))
    (list tex-file pdf-file)))

(defun engdoc-export-org-html (file output)
  "Export Org FILE to standalone HTML OUTPUT with document metadata."
  (require 'ox-html)
  (let ((engdoc--export-metadata (engdoc-read-metadata file))
        (engdoc--export-compact-items (engdoc--compact-layout file))
        (org-export-before-processing-functions
         (append (list #'engdoc-insert-item-summaries
                       #'engdoc-insert-export-metadata)
                 org-export-before-processing-functions))
        (org-export-with-toc t)
        (org-export-with-section-numbers t)
        (org-html-htmlize-output-type nil)
        (org-html-validation-link nil))
    (with-current-buffer (find-file-noselect file)
      (org-export-to-file 'html output nil nil nil nil '(:with-toc t)))
    (engdoc-verify-outputs (list output))
    output))

(defvar engdoc-document-types
  '(
    (project
     :filename "project.org"
     :description "Project planning, BOM, schedule, and agenda."
     :template "project/template.org"
     :module "engdoc-project"
     :exporter engdoc-project-export
     :outputs ("bom.xlsx" "schedule.xlsx" "agenda.html" "project.html")
     :python-dependencies ("openpyxl"))
    (requirements
     :filename "requirements.org"
     :description "System requirements specification"
     :template "requirements/template.org"
     :module "engdoc-requirements"
     :exporter engdoc-requirements-export
     :outputs ("requirements.tex" "requirements.pdf" "requirements.xlsx")
     :python-dependencies ("openpyxl"))
    (design
     :filename "design.org"
     :description "Engineering design description and design register."
     :template "design/template.org"
     :module "engdoc-design"
     :exporter engdoc-design-export
     :outputs ("design.tex" "design.pdf" "design.xlsx")
     :python-dependencies ("openpyxl"))
    (acceptance
     :filename "acceptance.org"
     :description "Acceptance procedures and blank execution templates."
     :template "acceptance/template.org"
     :module "engdoc-acceptance"
     :exporter engdoc-acceptance-export
     :compact-items (:title "Check"
                     :columns ("METHOD" "ACCEPTANCE_CRITERIA")
                     :hide ("STATUS" "OWNER"))
     :outputs ("acceptance.tex" "acceptance.pdf" "fat.xlsx" "sat.xlsx")
     :python-dependencies ("openpyxl"))
    (calibration
     :filename "calibration.org"
     :description "Calibration program, equipment register, and blank records."
     :template "calibration/template.org"
     :module "engdoc-calibration"
     :exporter engdoc-calibration-export
     :outputs ("calibration.tex" "calibration.pdf" "calibration.xlsx")
     :python-dependencies ("openpyxl"))
    (risk
     :filename "risk.org"
     :description "Risk and hazard analysis with mitigation traceability."
     :template "risk/template.org"
     :module "engdoc-risk"
     :exporter engdoc-risk-export
     :outputs ("risk.tex" "risk.pdf" "risk.xlsx")
     :python-dependencies ("openpyxl"))
    (installation
     :filename "installation.org"
     :description "Installation, commissioning, punch-list, and handover plan."
     :template "installation/template.org"
     :module "engdoc-installation"
     :exporter engdoc-installation-export
     :outputs ("installation.tex" "installation.pdf" "installation.xlsx")
     :python-dependencies ("openpyxl"))
    (service-manual
     :filename "service.org"
     :description "Service, maintenance, diagnostics, and blank work records."
     :template "service-manual/template.org"
     :module "engdoc-service"
     :exporter engdoc-service-export
     :outputs ("service.tex" "service.pdf" "service.xlsx")
     :python-dependencies ("openpyxl"))
    (user-manual
     :filename "user-manual.org"
     :description "Controlled safety, operation, recovery, and care guidance."
     :template "user-manual/template.org"
     :module "engdoc-user-manual"
     :exporter engdoc-user-manual-export
     :outputs ("user-manual.tex" "user-manual.pdf" "user-manual.html"
               "user-manual.xlsx")
     :python-dependencies ("openpyxl"))
    )
  "Registered engdoc document types.")

(defun engdoc--document-get (type property)
  "Return PROPERTY for document TYPE."
  (plist-get (cdr (assq type engdoc-document-types)) property))

(defun engdoc--document-types ()
  "Return registered document type names."
  (mapcar (lambda (entry)
            (symbol-name (car entry)))
          engdoc-document-types))

(defun engdoc--document-entry (type)
  "Return the registration entry for document TYPE.
Signal a user error when TYPE is not registered."
  (or (assq type engdoc-document-types)
      (user-error "Unknown engdoc document type: %s" type)))

(defun engdoc--load-document-type (type)
  "Load and return the exporter registered for document TYPE."
  (let* ((entry (engdoc--document-entry type))
         (properties (cdr entry))
         (module (plist-get properties :module))
         (exporter (plist-get properties :exporter)))
    (when module
      (let ((load-path
             (cons (expand-file-name
                    (format "documents/%s" type)
                    engdoc-directory)
                   load-path)))
        (require (intern module))))
    (unless (and exporter (fboundp exporter))
      (error "Exporter unavailable for %s: %s" type exporter))
    exporter))

(defconst engdoc--identifier-regexp "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'"
  "Pattern for controlled project and document identifiers.")

(defun engdoc--validate-identity (identity)
  "Signal a user error unless IDENTITY is usable.
IDENTITY is a plist with :name, :id, and optional :author."
  (let ((name (plist-get identity :name))
        (id (plist-get identity :id)))
    (when (or (null name) (string-empty-p (string-trim name)))
      (user-error "Project name must not be empty"))
    (unless (and id (string-match-p engdoc--identifier-regexp id))
      (user-error "Invalid project ID %S; use letters, digits, ., _, or -"
                  id))
    identity))

(defun engdoc-project-identity (directory)
  "Return the identity plist recorded in DIRECTORY's project.org, or nil."
  (let ((file (expand-file-name "project.org" directory)))
    (when (file-exists-p file)
      (list :name (engdoc-read-keyword file "ENGDOC_PROJECT_NAME")
            :id (engdoc-read-keyword file "ENGDOC_PROJECT_ID")
            :author (engdoc-read-keyword file "AUTHOR")))))

(defun engdoc-read-project-identity (&optional defaults)
  "Prompt for a project identity plist, offering DEFAULTS."
  (let* ((name (read-string "Project name: " (plist-get defaults :name)))
         (id (read-string "Project ID (e.g. ACME-0042): "
                          (plist-get defaults :id)))
         (author (read-string "Author / owner: "
                              (or (plist-get defaults :author)
                                  user-full-name))))
    (engdoc--validate-identity
     (list :name (string-trim name)
           :id (string-trim id)
           :author (and (not (string-empty-p (string-trim author)))
                        (string-trim author))))))

(defun engdoc--set-keyword (keyword value)
  "Set Org KEYWORD to VALUE in the current buffer when the keyword exists."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search t))
      (when (re-search-forward
             (format "^\\(#\\+%s:\\)[ \t]*\\(.*?\\)[ \t]*$" (regexp-quote keyword))
             nil t)
        (replace-match (concat (match-string 1) " " value) t t)))))

(defun engdoc--get-keyword (keyword)
  "Return Org KEYWORD's value in the current buffer, or nil."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search t))
      (when (re-search-forward
             (format "^#\\+%s:[ \t]*\\(.*?\\)[ \t]*$" (regexp-quote keyword))
             nil t)
        (match-string-no-properties 1)))))

(defun engdoc--replace-id-prefix (value old-id new-id)
  "Replace OLD-ID prefixes with NEW-ID in each identifier of VALUE."
  (if (or (null value) (null old-id) (string-empty-p old-id))
      value
    (replace-regexp-in-string
     (concat "\\(?:^\\|\\(?:[ \t,]\\)\\)\\(" (regexp-quote old-id) "\\)\\(?:-\\|\\b\\)")
     new-id value t t 1)))

(defun engdoc--apply-identity-to-buffer (identity)
  "Write IDENTITY into the controlled metadata of the current buffer.
Document and related-document IDs that begin with the buffer's previous
project ID are renamed to begin with the new project ID."
  (let ((old-id (engdoc--get-keyword "ENGDOC_PROJECT_ID"))
        (new-id (plist-get identity :id)))
    (engdoc--set-keyword "ENGDOC_PROJECT_NAME" (plist-get identity :name))
    (engdoc--set-keyword "ENGDOC_PROJECT_ID" new-id)
    (when (plist-get identity :author)
      (engdoc--set-keyword "AUTHOR" (plist-get identity :author)))
    (dolist (keyword '("ENGDOC_DOCUMENT_ID" "ENGDOC_RELATED_DOCUMENTS"))
      (let ((value (engdoc--get-keyword keyword)))
        (when value
          (engdoc--set-keyword
           keyword (engdoc--replace-id-prefix value old-id new-id)))))))

(defun engdoc--apply-identity-to-file (file identity)
  "Write IDENTITY into FILE, keeping any visiting buffer consistent."
  (let ((buffer (get-file-buffer file)))
    (when (and buffer (buffer-modified-p buffer))
      (user-error "Save or revert %s before changing project identity" file))
    (if buffer
        (with-current-buffer buffer
          (unless (verify-visited-file-modtime buffer)
            (revert-buffer t t t))
          (engdoc--apply-identity-to-buffer identity)
          (save-buffer))
      (with-temp-buffer
        (insert-file-contents file)
        (engdoc--apply-identity-to-buffer identity)
        (write-region nil nil file nil 'silent)))))

(defun engdoc--interactive-identity (directory)
  "Return DIRECTORY's project identity, prompting when it has none."
  (or (engdoc-project-identity directory)
      (engdoc-read-project-identity)))

(defun engdoc-new-document (type directory &optional identity)
  "Create an engdoc document of TYPE in DIRECTORY.
IDENTITY is a plist of :name, :id, and :author written into the new
document's metadata.  When nil, the identity in DIRECTORY's project.org is
used if present; otherwise the template's placeholder identity is kept."
  (interactive
   (let* ((type (intern (completing-read "Document type: "
                                         (engdoc--document-types) nil t)))
          (directory (read-directory-name "Project directory: "
                                          default-directory)))
     (list type directory (engdoc--interactive-identity directory))))

  (let* ((filename (engdoc--document-get type :filename))
         (template (engdoc--document-get type :template))
         (source (expand-file-name template engdoc-documents-directory))
         (destination (expand-file-name filename directory))
         (identity (or identity (engdoc-project-identity directory))))

    (when (file-exists-p destination)
      (user-error "%s already exists" destination))

    (unless (file-exists-p source)
      (user-error "Template not found: %s" source))

    (when identity
      (engdoc--validate-identity identity))

    (copy-file source destination)

    (when identity
      (engdoc--apply-identity-to-file destination identity))

    (find-file destination)))

(defcustom engdoc-project-directories
  '("figs" "datasheets" "purchasing" "exports" "records")
  "Directories created when initializing a project."
  :type '(repeat string)
  :group 'engdoc)

(defun engdoc-init (directory &optional identity)
  "Initialize an engineering project in DIRECTORY.
IDENTITY is a plist of :name, :id, and :author for project.org; it is
prompted for interactively."
  (interactive
   (list (read-directory-name "Project directory: ")
         (engdoc-read-project-identity)))

  (make-directory directory t)

  (dolist (name engdoc-project-directories)
    (make-directory
     (expand-file-name name directory) t))

  (engdoc-new-document 'project directory identity)

  (message "Initialized project: %s" directory))

(defun engdoc-add-document (type directory)
  "Add a document of TYPE to an engdoc project DIRECTORY.
The new document inherits the project identity from project.org."
  (interactive
   (list
    (intern (completing-read "Document type: "
                             (engdoc--document-types) nil t))
    (read-directory-name "Project directory: " default-directory)))
  (engdoc-new-document type directory
                       (if (called-interactively-p 'any)
                           (engdoc--interactive-identity directory)
                         (engdoc-project-identity directory))))

(defun engdoc-set-project-identity (directory identity)
  "Rewrite the project identity of every engdoc document in DIRECTORY.
IDENTITY is a plist of :name, :id, and :author.  Document IDs and related
document IDs that begin with each file's previous project ID are renamed
to begin with the new ID, so the project set stays consistent."
  (interactive
   (let ((directory (read-directory-name "Project directory: "
                                         default-directory)))
     (list directory
           (engdoc-read-project-identity
            (engdoc-project-identity directory)))))
  (engdoc--validate-identity identity)
  (let ((updated nil))
    (dolist (entry engdoc-document-types)
      (let ((file (expand-file-name (plist-get (cdr entry) :filename)
                                    directory)))
        (when (file-exists-p file)
          (engdoc--apply-identity-to-file file identity)
          (push (file-name-nondirectory file) updated))))
    (unless updated
      (user-error "No engdoc documents found in %s" directory))
    (message "Updated project identity in: %s"
             (string-join (nreverse updated) ", "))))

(defun engdoc-export (&optional directory)
  "Export all registered documents found in DIRECTORY."
  (interactive
   (list (read-directory-name
          "Export documents in directory: "
          default-directory)))

  (let ((directory (file-name-as-directory
                    (expand-file-name
                     (or directory default-directory))))
        (exported nil)
        (failed nil))

    ;; Validate relationships before any document replaces existing outputs.
    (when (seq-some
           (lambda (entry)
             (file-exists-p
              (expand-file-name (plist-get (cdr entry) :filename) directory)))
           engdoc-document-types)
      (engdoc-validate-project-set directory))

    (dolist (entry engdoc-document-types)
      (let* ((type (car entry))
             (filename (plist-get (cdr entry) :filename))
             (exporter (plist-get (cdr entry) :exporter))
             (file (expand-file-name filename directory)))

        (when (file-exists-p file)
          (condition-case err
              (progn
                (setq exporter (engdoc--load-document-type type))
                (funcall exporter file)
                (push type exported))

            (error
             (push (cons type (error-message-string err))
                   failed))))))

    (when (and (null failed)
               (engdoc-traceability-applicable-p directory))
      (condition-case err
          (progn
            (engdoc-export-traceability directory)
            (push 'traceability exported))
        (error
         (push (cons 'traceability (error-message-string err)) failed))))

    (setq exported (nreverse exported)
          failed (nreverse failed))

    (if failed
        (progn
          (dolist (failure failed)
            (message "Export failed [%s]: %s"
                     (car failure)
                     (cdr failure)))
          (user-error
           "Exported %d item(s); %d failed. See *Messages*"
           (length exported)
           (length failed)))
      (message "Exported %d item(s): %s"
               (length exported)
               (if exported
                   (mapconcat #'symbol-name exported ", ")
                 "none found")))))

(defun engdoc-project-set-script ()
  "Return the shared project-set validation and traceability script."
  (expand-file-name "export_traceability.py" engdoc-documents-directory))

(defun engdoc-validate-project-set (directory)
  "Validate controlled document relationships beneath DIRECTORY."
  (engdoc-run-python
   (engdoc-project-set-script)
   (list "--validate" (expand-file-name directory))
   "Validating document relationships"))

(defun engdoc-traceability-applicable-p (directory)
  "Return non-nil when DIRECTORY contains traceable source documents."
  (and (file-exists-p (expand-file-name "project.org" directory))
       (file-exists-p (expand-file-name "requirements.org" directory))))

(defun engdoc-export-traceability (directory)
  "Export project-level requirements traceability for DIRECTORY."
  (let ((export-directory
         (engdoc-export-directory (expand-file-name "project.org" directory))))
    (engdoc-with-export-transaction
     export-directory '("traceability.xlsx")
     (lambda (staging-directory)
       (engdoc-run-python
        (engdoc-project-set-script)
        (list (expand-file-name directory)
              (expand-file-name "traceability.xlsx" staging-directory))
        "Exporting requirements traceability")))))

(defun engdoc-batch-export ()
  "Export the project named by ENGDOC_PROJECT_DIRECTORY in batch Emacs.
Report failures as a concise message and a nonzero exit status rather
than a Lisp backtrace."
  (let ((directory (getenv "ENGDOC_PROJECT_DIRECTORY")))
    (condition-case err
        (progn
          (unless (and directory (not (string-empty-p directory)))
            (error "ENGDOC_PROJECT_DIRECTORY is not set"))
          (engdoc-check-setup)
          (engdoc-export directory))
      (error
       (message "engdoc: %s" (error-message-string err))
       (kill-emacs 1)))))

(defun engdoc-batch-init ()
  "Create a project in batch Emacs from environment variables.
ENGDOC_PROJECT_DIRECTORY, ENGDOC_PROJECT_NAME, and ENGDOC_PROJECT_ID are
required; ENGDOC_AUTHOR is optional.  ENGDOC_DOCUMENTS lists additional
space-separated document types to add after project.org."
  (condition-case err
      (let* ((directory (getenv "ENGDOC_PROJECT_DIRECTORY"))
             (author (getenv "ENGDOC_AUTHOR"))
             (identity (list :name (getenv "ENGDOC_PROJECT_NAME")
                             :id (getenv "ENGDOC_PROJECT_ID")
                             :author (and author (not (string-empty-p author))
                                          author)))
             (types (mapcar #'intern
                            (split-string (or (getenv "ENGDOC_DOCUMENTS") "")))))
        (unless (and directory (not (string-empty-p directory)))
          (error "ENGDOC_PROJECT_DIRECTORY is not set"))
        (when (file-exists-p (expand-file-name "project.org" directory))
          (error "%s already contains project.org" directory))
        (engdoc--validate-identity identity)
        (dolist (type types)
          (engdoc--document-entry type))
        (engdoc-init directory identity)
        (dolist (type types)
          (engdoc-new-document type directory identity))
        (message "Created %s with: project %s"
                 directory (mapconcat #'symbol-name types " ")))
    (error
     (message "engdoc: %s" (error-message-string err))
     (kill-emacs 1))))

(defun engdoc-export-directory (file)
  "Return the exports directory for FILE, creating it if necessary."
  (let ((directory
         (expand-file-name
          "exports"
          (file-name-directory (expand-file-name file)))))
    (make-directory directory t)
    directory))

(defun engdoc--log (format-string &rest args)
  "Append FORMAT-STRING and ARGS to the engdoc export log."
  (with-current-buffer (get-buffer-create "*engdoc-export*")
    (goto-char (point-max))
    (insert (apply #'format format-string args))))

(defun engdoc-require-executable (program purpose)
  "Return PROGRAM's path or signal an error mentioning PURPOSE."
  (or (executable-find program)
      (error "%s executable not found (%s)" purpose program)))

(defun engdoc-run-process (program args &optional description)
  "Run PROGRAM synchronously with ARGS and report failures clearly.
DESCRIPTION identifies the operation in the shared export log."
  (let* ((description (or description (file-name-nondirectory program)))
         (log-buffer (get-buffer-create "*engdoc-export*")))
    (engdoc--log "\n%s\nCommand: %s %s\n"
                 description program
                 (mapconcat #'shell-quote-argument args " "))
    (let* ((start (with-current-buffer log-buffer (point-max)))
           (status (apply #'process-file program nil log-buffer nil args)))
      (unless (and (integerp status) (zerop status))
        (let ((output (string-trim
                       (with-current-buffer log-buffer
                         (buffer-substring-no-properties start (point-max))))))
          (if noninteractive
              ;; Batch sessions have no buffer to inspect; show the output.
              (unless (string-empty-p output)
                (message "%s" output))
            (display-buffer log-buffer))
          (error "%s failed (exit status %s)%s"
                 description status
                 (if (string-empty-p output)
                     ""
                   (concat ": " (car (last (split-string output "\n" t)))))))))))

(defun engdoc-run-python (script args &optional description)
  "Run Python SCRIPT with ARGS, using the configured interpreter."
  (let ((python (engdoc-require-executable (engdoc-python) "Python")))
    (unless (file-exists-p script)
      (error "Python exporter missing: %s" script))
    (engdoc-run-process python (cons script args) description)))

(defun engdoc-verify-outputs (outputs)
  "Signal an error unless every file in OUTPUTS exists and is nonempty."
  (dolist (output outputs)
    (unless (and (file-exists-p output)
                 (> (file-attribute-size (file-attributes output)) 0))
      (error "Expected export missing or empty: %s" output))))

(defun engdoc--commit-outputs (staging-directory export-directory names)
  "Replace NAMES in EXPORT-DIRECTORY with files from STAGING-DIRECTORY.
Restore every previous artifact if any replacement fails."
  (let ((backup-directory
         (make-temp-file
          (expand-file-name ".engdoc-backup-" export-directory) t))
        (backed-up nil)
        (installed nil))
    (condition-case error-data
        (progn
          ;; Preserve the complete old set before replacing any member.
          (dolist (name names)
            (let ((destination (expand-file-name name export-directory))
                  (backup (expand-file-name name backup-directory)))
              (when (file-exists-p destination)
                (make-directory (file-name-directory backup) t)
                (rename-file destination backup)
                (push (cons backup destination) backed-up))))
          (dolist (name names)
            (let ((source (expand-file-name name staging-directory))
                  (destination (expand-file-name name export-directory)))
              (make-directory (file-name-directory destination) t)
              (rename-file source destination)
              (push destination installed)))
          (delete-directory backup-directory t))
      (error
       (dolist (destination installed)
         (when (file-exists-p destination)
           (delete-file destination)))
       (dolist (pair backed-up)
         (when (file-exists-p (car pair))
           (make-directory (file-name-directory (cdr pair)) t)
           (rename-file (car pair) (cdr pair) t)))
       (when (file-exists-p backup-directory)
         (delete-directory backup-directory t))
       (signal (car error-data) (cdr error-data))))))

(defun engdoc-with-export-transaction (export-directory outputs function)
  "Call FUNCTION with a staging directory, then atomically replace OUTPUTS.
No existing artifact in EXPORT-DIRECTORY is changed unless FUNCTION succeeds
and every staged output is present and nonempty. If replacement itself fails,
the previous complete output set is restored."
  (let ((staging-directory
         (make-temp-file
          (expand-file-name ".engdoc-stage-" export-directory) t)))
    (unwind-protect
        (progn
          (funcall function staging-directory)
          (engdoc-verify-outputs
           (mapcar (lambda (name)
                     (expand-file-name name staging-directory))
                   outputs))
          (engdoc--commit-outputs staging-directory export-directory outputs))
      (when (file-exists-p staging-directory)
        (delete-directory staging-directory t)))))

(defun engdoc-check-setup ()
  "Check the local tools and document registrations used by engdoc."
  (interactive)
  (let ((python (engdoc-require-executable (engdoc-python) "Python"))
        (dependencies nil))
    (dolist (entry engdoc-document-types)
      (let ((type (car entry))
            (properties (cdr entry)))
        (dolist (property '(:filename :description :template :module
                            :exporter :outputs))
          (unless (plist-get properties property)
            (error "%s registration is missing %s" type property)))
        (unless (file-exists-p
                 (expand-file-name (plist-get properties :template)
                                   engdoc-documents-directory))
          (error "%s template is missing" type))
        (dolist (dependency (plist-get properties :python-dependencies))
          (cl-pushnew dependency dependencies :test #'string=))
        (engdoc--load-document-type type)))
    (when dependencies
      (engdoc-run-process
       python
       (list "-c" (format "import %s" (mapconcat #'identity dependencies ", ")))
       "Checking Python dependencies"))
    (message "engdoc setup is ready: %d document types, Python %s"
             (length engdoc-document-types) python)))


(provide 'engdoc)

;;; engdoc.el ends here
